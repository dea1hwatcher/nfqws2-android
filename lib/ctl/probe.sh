#!/system/bin/sh
# lib/ctl/probe.sh — probe
# Network identity, connectivity probes (HTTP/TLS/QUIC), TCP 16 KB/DNS/Telegram
# diagnostics, domain/page-host checkers, live stability/DPI distance probes,
# and GoogleVideo/Telegram discovery.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# ---------------------------------------------------------------- connectivity check
# probe_tool() lives in lib/probe.sh; executed on-device so each check opens a fresh TLS connection.
PROBE_APP_RULE=""
setup_probe_app_rule() {
  uid0_probe_rule_acquire "ctl:$$"
  if [ -s "$STATE_DIR/probe_app_rule" ]; then
    PROBE_APP_RULE=$(cat "$STATE_DIR/probe_app_rule" 2>/dev/null)
  fi
}
cleanup_probe_app_rule() {
  uid0_probe_rule_release "ctl:$$" "${1:-}"
  if [ ! -f "$STATE_DIR/probe_app_rule" ]; then
    PROBE_APP_RULE=""
  fi
}

resolve_probe_target() { # <host[/path]> -> resolved target
  local target="$1"
  case "$target" in
    googlevideo.com|www.googlevideo.com|googlevideo.com/*|www.googlevideo.com/*)
      local gv_host
      gv_host=$(resolve_googlevideo_cdn 2>/dev/null)
      if [ -n "$gv_host" ]; then
        case "$target" in
          */*) target="$gv_host/${target#*/}" ;;
          *) target="$gv_host" ;;
        esac
      fi
      ;;
  esac
  printf '%s' "$target"
}

is_public_ipv4() { # <ip> -> return 0 if valid public IPv4 (excludes Fake-IP / RFC1918 / stubs)
  local ip="$1"
  case "$ip" in
    ''|*[!0-9.]*|*..*|.*|*.) return 1 ;;
  esac
  printf '%s\n' "$ip" | awk -F. '
    NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i + 0 > 255) exit 1 }
  ' || return 1
  case "$ip" in
    127.*|0.*|10.*|192.168.*|169.254.*|198.18.*|198.19.*|100.64.*|195.82.146.214|82.202.164.12)
      return 1 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[0-1].*)
      return 1 ;;
  esac
  return 0
}

extract_doh_ipv4() { # stdin JSON -> first public IPv4
  local cand
  for cand in $(tr ',' '\n' | sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p'); do
    if is_public_ipv4 "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

resolve_real_ipv4() { # <host> [curl_bin] -> prints first public IPv4 (DoH fallback bypasses Fake-IP)
  local host
  local bin="${2:-}"
  local ip=""
  local resp=""
  local to=""
  host=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#/.*##; s/:[0-9]*$//')
  case "$host" in
    ''|*[!a-z0-9.-]*|-*|*..*) return 1 ;;
  esac

  ip=$(ping -c 1 -W 2 "$host" 2>/dev/null | sed -n '1s/^PING [^(]*(\([0-9.]*\)).*/\1/p')
  if is_public_ipv4 "$ip"; then
    printf '%s' "$ip"
    return 0
  fi

  if command -v nslookup >/dev/null 2>&1; then
    ip=$(nslookup "$host" 2>/dev/null | awk '
      /^Name:/ { seen = 1; next }
      seen && /^Address/ {
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print $i; exit }
        }
      }' 2>/dev/null)
    if is_public_ipv4 "$ip"; then
      printf '%s' "$ip"
      return 0
    fi
  fi

  [ -n "$bin" ] || return 1
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  resp=$($to "$bin" -s -m 4 --connect-timeout 3 "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null)
  if [ -z "$resp" ]; then
    resp=$($to "$bin" -s -k -m 4 --connect-timeout 3 "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null)
  fi
  if [ -n "$resp" ]; then
    ip=$(printf '%s\n' "$resp" | extract_doh_ipv4)
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
  fi

  resp=$($to "$bin" -s -k -m 4 --connect-timeout 3 --resolve "dns.google:443:8.8.8.8" "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null)
  if [ -n "$resp" ]; then
    ip=$(printf '%s\n' "$resp" | extract_doh_ipv4)
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
  fi

  resp=$($to "$bin" -s -k -m 4 --connect-timeout 3 -H "accept: application/dns-json" "https://cloudflare-dns.com/dns-query?name=${host}&type=A" 2>/dev/null)
  if [ -n "$resp" ]; then
    ip=$(printf '%s\n' "$resp" | extract_doh_ipv4)
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
  fi

  return 1
}

probe_ip_vs_sni() { # <host> <kind> <curl_bin> -> prints sni_filter | ip_drop | ""
  local host="$1"
  local kind="$2"
  local bin="$3"
  local real_ip=""
  local ctrl_host=""
  local h
  local to=""
  local rc=0
  [ "$kind" = "curl" ] || return 0
  real_ip=$(resolve_real_ipv4 "$host" "$bin" 2>/dev/null) || return 0
  is_public_ipv4 "$real_ip" || return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  for h in www.iana.org www.wikipedia.org; do
    if $to "$bin" -sIk -m 4 --connect-timeout 3 -o /dev/null "https://${h}/" >/dev/null 2>&1; then
      ctrl_host="$h"
      break
    fi
  done
  [ -n "$ctrl_host" ] || return 0

  # Test target IP with neutral SNI; -k avoids static-curl CA-bundle failures on Android
  $to "$bin" -sIk -m 4 --connect-timeout 3 --resolve "${ctrl_host}:443:${real_ip}" -o /dev/null "https://${ctrl_host}/" >/dev/null 2>&1
  rc=$?
  if [ "$rc" = "0" ] || [ "$rc" = "60" ]; then
    printf 'sni_filter'
  elif [ "$rc" = "28" ] || [ "$rc" = "7" ]; then
    printf 'ip_drop'
  fi
  return 0
}

is_block_notice() { # <body_file> -> return 0 if block page/stub, 1 otherwise
  local f="$1"
  if [ ! -f "$f" ] || [ ! -s "$f" ]; then return 1; fi
  local title
  title=$(head -c 8192 "$f" 2>/dev/null | tr '\n\r' '  ' | awk '{
    low = tolower($0)
    s = index(low, "<title")
    if (!s) exit
    rest = substr($0, s)
    lowr = substr(low, s)
    gt = index(lowr, ">")
    if (!gt) exit
    after = substr(rest, gt + 1)
    low_a = substr(lowr, gt + 1)
    et = index(low_a, "</title>")
    if (!et) exit
    print substr(after, 1, et - 1)
    exit
  }' 2>/dev/null)
  if [ -n "$title" ]; then
    if printf '%s\n' "$title" | grep -Eqi 'blocked|заблокирован|доступ ограничен|страница заблокирована'; then
      return 0
    fi
  fi
  local sz
  sz=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  if [ -n "$sz" ] && [ "$sz" -gt 0 ] && [ "$sz" -lt 16384 ]; then
    if grep -qF "blocked_packages" "$f" 2>/dev/null; then
      return 1
    fi
    if grep -Eqi '(заблокирован|доступ ограничен|страница заблокирована|реестр.*запрещенных|единый реестр|eais\.rkn|eais\.gov\.ru|zapret-info)' "$f" 2>/dev/null; then
      return 0
    fi
  fi
  return 1
}

rand_hex() {
  od -An -N2 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || echo "$$"
}

PROBE_PQ_CURVE=""
PROBE_PQ_CHECKED=0
detect_pq_curve() {
  local bin="${1:-curl}"
  [ "$PROBE_PQ_CHECKED" -eq 1 ] && return 0
  PROBE_PQ_CHECKED=1
  if [ -n "$PROBE_PQ_CURVE" ] || [ "${PROBE_NO_PQ:-0}" = "1" ]; then
    return 0
  fi
  if [ -f "$STATE_DIR/probe_pq_curve" ]; then
    PROBE_PQ_CURVE=$(cat "$STATE_DIR/probe_pq_curve" 2>/dev/null)
    return 0
  fi
  if "$bin" --help 2>&1 | grep -q -- '--curves'; then
    local g
    for g in "X25519Kyber768Draft00:X25519" "X25519MLKEM768:X25519"; do
      if "$bin" --curves "$g" --version >/dev/null 2>&1; then
        PROBE_PQ_CURVE="$g"
        local pq_tmp="$STATE_DIR/probe_pq_curve.tmp.$$"
        if printf '%s\n' "$g" > "$pq_tmp" 2>/dev/null; then
          mv -f "$pq_tmp" "$STATE_DIR/probe_pq_curve" 2>/dev/null || rm -f "$pq_tmp"
        fi
        break
      fi
    done
  fi
  return 0
}

uptime_diff_ms() {
  awk -v t0="${1:-0}" -v t1="${2:-0}" 'BEGIN { d = t1 - t0; if (d < 0) d = 0; printf "%.0f", d * 10 }'
}

probe_attempt() { # <kind> <bin_path> <host[/path]> [proto 1=http, 2=tls1.2, 3=tls1.3, 4=quic] -> "ok <ms>" | "fail <reason>" | "skip <reason>"
  local kind="$1"
  local bin="$2"
  local target="$3"
  local proto="${4:-3}"
  local t0
  local t1
  local out
  local rc
  local to=""
  local max_t="${PROBE_MAX_TIME:-8}"
  local conn_t="${PROBE_CONN_TIMEOUT:-5}"
  local redir_m="${PROBE_MAX_REDIRS:-5}"
  local sh_t="${PROBE_SH_TIMEOUT:-10}"
  target=$(resolve_probe_target "$target")
  local host="${target%%/*}"
  local path="${target#*/}"
  if [ "$host" = "$path" ]; then path=""; else path="/$path"; fi
  command -v timeout >/dev/null 2>&1 && to="timeout $sh_t"
  # Parallel bench restricts slot probe to dedicated local port range to isolate traffic
  local lp=""
  [ -n "${PROBE_LOCAL_PORT:-}" ] && lp="--local-port $PROBE_LOCAL_PORT"
  [ "${PROBE_FORCE_IPV4:-0}" = "1" ] && lp="$lp -4"
  t0=$(uptime_cs)
  local tmp_body
  local jar
  # $RANDOM is empty in busybox ash, and $$ is shared by every probe subshell,
  # so the fallback borrows entropy that exists on Android
  tmp_body=$(mktemp "${TMPDIR:-/tmp}/probe_body.XXXXXX" 2>/dev/null || echo "$STATE_DIR/probe_body.$$.$(rand_hex).tmp")
  jar=$(mktemp "$STATE_DIR/probe.ck.XXXXXX" 2>/dev/null || echo "$STATE_DIR/probe.ck.$$.$(rand_hex).tmp")
  trap 'rm -f "$tmp_body" "$jar"' EXIT
  trap 'trap - EXIT; rm -f "$tmp_body" "$jar"; exit 130' INT TERM

  case "$proto" in
    1) # Plain HTTP (port 80)
      local url="http://${host}:80${path:-/}"
      if [ "$kind" = "curl" ]; then
        out=$($to "$bin" $lp -s -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
          -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' "$url" 2>&1); rc=$?
      fi
      ;;
    2) # TLS 1.2 (port 443)
      local url="https://${target}"
      if [ "$kind" = "curl" ]; then
        if [ "$host" = "gateway.discord.gg" ]; then
          out=$($to "$bin" $lp -s -k --tlsv1.2 --tls-max 1.2 \
            -H "Upgrade: websocket" -H "Connection: Upgrade" \
            -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
            -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "https://gateway.discord.gg/?v=10&encoding=json" 2>&1); rc=$?
        else
          out=$($to "$bin" $lp -s -k --tlsv1.2 --tls-max 1.2 -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
        fi
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' --no-check-certificate "$url" 2>&1); rc=$?
      fi
      ;;
    3) # TLS 1.3 (port 443)
      local url="https://${target}"
      if [ "$kind" = "curl" ]; then
        local pq=""
        if [ "$PROBE_PQ_CHECKED" -eq 0 ]; then
          detect_pq_curve "$bin"
        fi
        [ -n "$PROBE_PQ_CURVE" ] && pq="--curves $PROBE_PQ_CURVE"
        if [ "$host" = "gateway.discord.gg" ]; then
          out=$($to "$bin" $lp $pq -s -k --tlsv1.3 \
            -H "Upgrade: websocket" -H "Connection: Upgrade" \
            -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
            -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "https://gateway.discord.gg/?v=10&encoding=json" 2>&1); rc=$?
        else
          out=$($to "$bin" $lp $pq -s -k --tlsv1.3 -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
        fi
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' --no-check-certificate "$url" 2>&1); rc=$?
      fi
      ;;
    4) # QUIC / HTTP/3 (UDP 443)
      rm -f "$tmp_body" "$jar"
      if grep -qFix "$host" "$LISTS_DIR/quic_unsupported.list" 2>/dev/null; then
        echo "skip quic_unsupported"
        return
      fi
      if [ "$kind" = "curl" ] && "$bin" --help 2>&1 | grep -q '\-\-http3'; then
        out=$($to "$bin" $lp -s -k --http3-only -m 6 --connect-timeout 4 -o /dev/null \
          -A 'Mozilla/5.0' "https://${target}" 2>&1); rc=$?
      else
        echo "skip quic_unsupported"
        return
      fi
      ;;
    *)
      rm -f "$tmp_body" "$jar"
      echo "fail other"
      return
      ;;
  esac

  t1=$(uptime_cs)
  local redir
  local eff_url
  local http_code
  redir=$(printf '%s\n' "$out" | sed -n 's/^REDIRECT_URL://p')
  eff_url=$(printf '%s\n' "$out" | sed -n 's/^EFFECTIVE_URL://p')
  http_code=$(printf '%s\n' "$out" | sed -n 's/^HTTP_CODE://p')
  case "$redir" in
    *rkn.gov.ru*|*eais.*|*warning.rt.ru*|*blackhole*|*zapret*|https:///*)
      rm -f "$tmp_body" "$jar"
      echo "fail isp_redir"
      return ;;
  esac
  case "$eff_url" in
    *rkn.gov.ru*|*eais.*|*warning.rt.ru*|*blackhole*|*zapret*|https:///*)
      rm -f "$tmp_body" "$jar"
      echo "fail isp_redir"
      return ;;
  esac

  if is_block_notice "$tmp_body"; then
    rm -f "$tmp_body" "$jar"
    echo "fail isp_redir"
    return
  fi

  # A redirect that lands on another site is how a stub answers: the real host
  # never speaks, something else does. Same host, or a subdomain of it in either
  # direction (www.example.com -> example.com), is ordinary navigation.
  if [ -n "$eff_url" ]; then
    local eff_host
    eff_host=$(printf '%s' "$eff_url" | sed 's#^[a-z]*://##; s#/.*##; s#:[0-9]*$##')
    if [ -n "$eff_host" ] && [ "$eff_host" != "$host" ]; then
      case "$eff_host" in
        *".$host") : ;;
        *)
          case "$host" in
            *".$eff_host") : ;;
            *) rm -f "$tmp_body" "$jar"; echo "fail foreign_redir"; return ;;
          esac ;;
      esac
    fi
  fi

  if [ "$host" = "gateway.discord.gg" ] && [ "$kind" = "curl" ] && [ "$rc" = 0 ]; then
    rm -f "$tmp_body" "$jar"
    if [ "$http_code" = "101" ]; then
      echo "ok $(uptime_diff_ms "$t0" "$t1")"
    else
      echo "fail ws_blocked"
    fi
    return
  fi

  local body_sz=0
  if [ -f "$tmp_body" ]; then
    body_sz=$(wc -c < "$tmp_body" 2>/dev/null | tr -d ' ')
    case "$body_sz" in
      ''|*[!0-9]*) body_sz=0 ;;
    esac
  fi
  rm -f "$tmp_body" "$jar"
  if [ "$rc" = 0 ]; then echo "ok $(uptime_diff_ms "$t0" "$t1")"; return; fi
  # Followed maximum redirects (bot cookie protection loop, e.g. Cloudflare / mi.com)
  # Server answered repeatedly over HTTP/TLS, so DPI did not block it: site is reachable
  if [ "$kind:$rc" = "curl:47" ]; then
    echo "ok $(uptime_diff_ms "$t0" "$t1")"
    return
  fi
  case "$kind:$rc:$out" in
    wget:*"server returned error"*|curl:22:*)
      echo "ok $(uptime_diff_ms "$t0" "$t1")"
      return
      ;;
  esac

  if [ "$body_sz" -gt 0 ]; then
    case "$kind:$rc" in
      curl:18|curl:28|curl:52|curl:56|*:124|*:143)
        if [ "$body_sz" -le 17408 ]; then
          echo "fail freeze"
          return
        fi
        if [ "$body_sz" -le 30000 ]; then
          echo "fail late_freeze"
          return
        fi
        ;;
    esac
  fi

  case "$kind:$rc:$out" in
    curl:35:*)
      case "$out" in
        *alert*|*Alert*|*unrecognized_name*|*handshake_failure*) echo "fail tls_alert" ;;
        *wrong\ version*|*record\ overflow*|*illegal\ parameter*) echo "fail tls_spoof" ;;
        *Russian\ Trusted*|*Ministry\ of\ Digital*) echo "fail ru_ca" ;;
        *certificate*|*self-signed*|*expired*) echo "fail tls_mitm" ;;
        *) echo "fail tls" ;;
      esac ;;
    curl:60:*)
      case "$out" in
        *Russian\ Trusted*|*Ministry\ of\ Digital*) echo "fail ru_ca" ;;
        *) echo "fail tls_mitm" ;;
      esac ;;
    curl:52:*|curl:56:*)
      case "$out" in
        *reset*|*Reset*|*connection\ reset*|*broken\ pipe*) echo "fail tls_rst" ;;
        *invalid\ HTTP*|*Invalid\ HTTP*) echo "fail not_http" ;;
        *) echo "fail reset" ;;
      esac ;;
    curl:28:*|*:124:*|*:143:*)
      case "$out" in
        *connect*|*handshake*|*SSL*|*TLS*) echo "fail drop" ;;
        *) echo "fail timeout" ;;
      esac ;;
    curl:6:*|*"bad address"*|*"resolve"*|*"unknown host"*) echo "fail dns_fail" ;;
    curl:7:*|*"refused"*) echo "fail refused" ;;
    *) echo "fail other" ;;
  esac
}

# Retry request on same connection: detects mid-stream DPI freeze
probe_keepalive() { # <curl_path> <host[/path]>
  local bin="$1"
  local url="https://$2"
  local out
  local rc
  local to=""
  local rate="--rate 30/m"
  command -v timeout >/dev/null 2>&1 && to="timeout 25"
  while :; do
# 2s rate limit between requests (--rate)
    out=$($to "$bin" -s -k -o /dev/null -o /dev/null $rate -m 8 --connect-timeout 6 -A 'Mozilla/5.0' \
      -w '%{http_code} %{num_connects}\n' "$url" "$url" 2>/dev/null); rc=$?
# Legacy curl without --rate: execute without delay
    [ "$rc" = 2 ] && [ -n "$rate" ] && { rate=""; continue; }
    break
  done
  printf '%s\n' "$out" | awk 'NR == 1 { first = $1 } NR == 2 { code = $1; nc = $2 } END {
    if (first == "" || first == "000") print "skip"
    else if (code == "000" && nc == "0") print "stall"
    else print "ok" }'
}

cmd_net_info() {
  local ip=""
  local loc=""
  local isp=""
  local asn=""
  local iface=""
  local gw=""
  local dns1=""
  local dns2=""
  local tool
  local kind
  local bin
  local to=""
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  if [ "$kind" = "curl" ]; then
    local trace
    trace=$($to "$bin" -s -m 4 https://cloudflare.com/cdn-cgi/trace 2>/dev/null)
    ip=$(printf '%s\n' "$trace" | sed -n 's/^ip=//p')
    loc=$(printf '%s\n' "$trace" | sed -n 's/^loc=//p')
    local ipapi
    ipapi=$($to "$bin" -s -m 4 "http://ip-api.com/json/?fields=isp,as" 2>/dev/null)
    if [ -n "$ipapi" ]; then
      isp=$(printf '%s\n' "$ipapi" | sed -n 's/.*"isp":"\([^"]*\)".*/\1/p')
      asn=$(printf '%s\n' "$ipapi" | sed -n 's/.*"as":"\([^"]*\)".*/\1/p')
    fi
  fi

  iface=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
  gw=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
  dns1=$(getprop net.dns1 2>/dev/null)
  dns2=$(getprop net.dns2 2>/dev/null)
  [ -z "$dns1" ] && [ -f /etc/resolv.conf ] && dns1=$(awk '/nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null)

  local cur_strat
  cur_strat=$(get_current_strategy)

  printf 'NET\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "${ip:-—}" "${loc:-—}" "${isp:-—}" "${asn:-—}" \
    "${iface:-—}" "${gw:-—}" "${dns1:-—}${dns2:+,$dns2}" \
    "$(is_running && echo running || echo stopped)" "${cur_strat:-—}"
}

cmd_probe_all_inner() {
  local kind="$1"
  local bin="$2"
  local target="${3:-}"
  local custom_list="${4:-$LISTS_DIR/probe_hosts.list}"
  local i=0
  local h
  local batch=0
  local probe_hosts_file="$STATE_DIR/probe.hosts.$$"
  rm -f "$probe_hosts_file"
  if [ -n "$target" ]; then
    printf '%s\n' "$(resolve_probe_target "$target")" > "$probe_hosts_file"
  else
    grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$custom_list" 2>/dev/null | tr -d '\r' | while IFS= read -r h; do
      [ -n "$h" ] && printf '%s\n' "$(resolve_probe_target "$h")" >> "$probe_hosts_file"
    done
  fi
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    printf 'H\t%s\t%s\n' "$i" "$h"
    i=$((i + 1))
  done < "$probe_hosts_file"
  [ "$kind" = "curl" ] && detect_pq_curve "$bin"
  i=0
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    (
      local k=1
      local r=""
      local r1=""
      local r2=""
      local r3=""
      local r4=""
      while [ "$k" -le 4 ]; do
        r=$(probe_attempt "$kind" "$bin" "$h" "$k")
        printf 'R\t%s\t%s\t%s\n' "$i" "$k" "$r"
        case "$k" in
          1) r1="$r" ;;
          2) r2="$r" ;;
          3) r3="$r" ;;
          4) r4="$r" ;;
        esac
        k=$((k + 1))
      done

# Differential report TLS 1.2 vs TLS 1.3
      local st2="${r2%% *}"
      local st3="${r3%% *}"
      if [ "$st2" = "ok" ] && [ "$st3" != "ok" ]; then
        printf 'TLS_DIFF\t%s\t%s\ttls13_blocked\tTLS 1.3 заблокирован ТСПУ, TLS 1.2 доступен\n' "$i" "$h"
      elif [ "$st3" = "ok" ] && [ "$st2" != "ok" ]; then
        printf 'TLS_DIFF\t%s\t%s\ttls12_blocked\tTLS 1.2 заблокирован ТСПУ, TLS 1.3 доступен\n' "$i" "$h"
      elif [ "$st2" = "ok" ] && [ "$st3" = "ok" ]; then
        printf 'TLS_DIFF\t%s\t%s\tboth_ok\tОба протокола (TLS 1.2 и 1.3) доступны\n' "$i" "$h"
      elif [ "$st2" != "ok" ] && [ "$st3" != "ok" ]; then
        local upper_h
        local r_upper
        upper_h=$(printf '%s' "$h" | tr 'a-z' 'A-Z')
        r_upper=$(probe_attempt "$kind" "$bin" "$upper_h" 3)
        if [ "${r_upper%% *}" = "ok" ]; then
          printf 'TLS_DIFF\t%s\t%s\tsni_case_bypass\tТСПУ фильтрует строковый SNI (открывается в верхнем регистре)\n' "$i" "$h"
        else
          local disc=""
          local rsn2="${r2#* }"
          local rsn3="${r3#* }"
          case "$rsn2:$rsn3" in
            *drop*|*timeout*) disc=$(probe_ip_vs_sni "$h" "$kind" "$bin") ;;
          esac
          if [ "$disc" = "ip_drop" ]; then
            printf 'TLS_DIFF\t%s\t%s\tip_drop\tIP-блокировка / IP-дроп (стратегии nfqws2 бессильны, нужен туннель)\n' "$i" "$h"
          elif [ "$disc" = "sni_filter" ]; then
            printf 'TLS_DIFF\t%s\t%s\tsni_filter\tSNI-фильтр подтверждён (сервер отвечает с чужим SNI — обход применим)\n' "$i" "$h"
          else
            printf 'TLS_DIFF\t%s\t%s\tboth_blocked\tОба протокола (TLS 1.2 и 1.3) заблокированы\n' "$i" "$h"
          fi
        fi
      fi

# QUIC auto-diagnostics
      local st4="${r4%% *}"
      if { [ "$st2" = "ok" ] || [ "$st3" = "ok" ]; } && [ "$st4" = "fail" ]; then
        printf 'QUIC_STATUS\t%s\t%s\tblocked\tQUIC (HTTP/3) глушится провайдером, HTTPS доступен\n' "$i" "$h"
      elif [ "$st4" = "ok" ]; then
        printf 'QUIC_STATUS\t%s\t%s\tok\tQUIC (HTTP/3) доступен\n' "$i" "$h"
      fi
    ) &
    PROBE_WORKERS="$PROBE_WORKERS $!"
    batch=$((batch + 1))
    if [ "$batch" -ge 8 ]; then
      wait
      PROBE_WORKERS=""
      batch=0
    fi
    i=$((i + 1))
  done < "$probe_hosts_file"
  wait
  PROBE_WORKERS=""
  rm -f "$probe_hosts_file"
}

cmd_tcp16_status() {
  local asns="none"
  local nets=0
  local snis=0
  if [ -f "$STATE_DIR/tcp16_asn.txt" ]; then
    asns=$(tr '\n' ' ' < "$STATE_DIR/tcp16_asn.txt" 2>/dev/null | sed 's/[[:space:]]*$//')
    [ -z "$asns" ] && asns="none"
  fi
  [ -f "$STATE_DIR/tcp16_nets.txt" ] && nets=$(grep -c '^[0-9]' "$STATE_DIR/tcp16_nets.txt" 2>/dev/null || :)
  [ -n "$nets" ] || nets=0
  [ -f "$STATE_DIR/tcp16_sni.txt" ] && snis=$(grep -c '^[0-9]' "$STATE_DIR/tcp16_sni.txt" 2>/dev/null || :)
  [ -n "$snis" ] || snis=0
  printf '{"asns":"%s","nets":%d,"snis":%d}\n' "$(json_str "$asns")" "$nets" "$snis"
}

cmd_probe_tcp16() {
  local tool
  local kind
  local bin
  local to=""
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "curl" ] || return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 8"

  local targets=""
  if [ -f "$LISTS_DIR/tcp16.list" ]; then
    targets=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LISTS_DIR/tcp16.list" 2>/dev/null | tr -d '\r')
  fi
  [ -z "$targets" ] && targets="Hetzner_HE-01|91.98.156.82|443|
Hetzner_Cloud_2_HE-03|5.161.249.234|443|
Cloudflare_CF-01|172.67.70.222|443|
Cloudflare_CF-03|104.18.63.125|443|
CDN77_#1_CDN-02|195.181.167.155|443|
Akamai_1_AK-01|23.222.76.4|443|
AWS_1_AWS-02|3.165.188.250|443|
Contabo_1_CNT-01|173.249.28.198|443|
Fastly_FST-01|151.101.66.245|443|www.jetblue.com
Fastly_GitHub_108_FST-03|185.199.108.133|443|release-assets.githubusercontent.com
Google_Cloud_GC-01|147.189.239.240|443|
Oracle_Cloud_OR-01|153.72.114.110|443|
OVH_OVH-01|5.196.63.68|443|"

  # 4 KB per step over one keep-alive connection, because that is how the
  # transfer-window filter is met in life: it cuts a session after a volume, not
  # after one oversized request. curl keeps its connection cache across --next
  # segments, so the steps ride one socket and the step that died is the mark —
  # a number, instead of "somewhere between 16 and 32 KB".
  #
  # Five steps, not ten: every step carries its own X-Pad argument, so the whole
  # command line is the sum of them. Ten steps to 40 KB would put ~220 KiB of
  # arguments on the stack, and Android's total argv budget is historically 32
  # pages (128 KiB) — the same E2BIG that v3.3.1 fixed, only on the way in.
  # Five steps reach 20 KB, which is the window this test is named after.
  local chunk=4096
  local steps=5
  local pad_chunk
  pad_chunk=$(printf '%*s' "$chunk" '' | tr ' ' 'a')
  local has_next=0
  "$bin" --help 2>&1 | grep -q -- '--next' && has_next=1
  local to_many=""
  command -v timeout >/dev/null 2>&1 && to_many="timeout 40"
  # Kept for the fallback below: a curl without --next gets the three fixed sizes.
  local pad16
  local pad24
  local pad32
  pad16=$(printf '%*s' 16384 '' | tr ' ' 'a')
  pad24=$(printf '%*s' 24576 '' | tr ' ' 'b')
  pad32=$(printf '%*s' 32768 '' | tr ' ' 'c')

  local idx=0
  printf '%s\n' "$targets" | while IFS='|' read -r provider ip port sni; do
    if [ -z "$provider" ] || [ -z "$ip" ]; then continue; fi
    [ -z "$port" ] && port=443
    local proto="https"
    local url
    local rargs=""
    [ "$port" = "80" ] && proto="http"
    if [ -n "$sni" ]; then
      rargs="--resolve $sni:$port:$ip -H Host:$sni"
      url="$proto://$sni:$port/"
    else
      url="$proto://$ip:$port/"
    fi

    # Step 1: 0KB probe — reachability, and the clean timing below
    local out0
    local rc0
    out0=$($to "$bin" -sS -k -o /dev/null $rargs -m 5 --connect-timeout 4 -w "%{time_total}" "$url" 2>&1); rc0=$?
    if [ "$rc0" != 0 ] && [ "$rc0" != 22 ]; then
      case "$rc0" in
        35|51|58|59|60|77) printf 'T16\t%s\t%s\t%s\t%s\ttls\t%s\n' "$idx" "$provider" "$ip" "$port" "$rc0" ;;
        *) printf 'T16\t%s\t%s\t%s\t%s\tunreachable\t%s\n' "$idx" "$provider" "$ip" "$port" "0KB" ;;
      esac
      idx=$((idx + 1))
      continue
    fi

    local kb=""
    if [ "$has_next" = 1 ]; then
      set --
      local step=1
      local pad_step=""
      while [ "$step" -le "$steps" ]; do
        [ "$step" -gt 1 ] && set -- "$@" --next
        # Grown by one chunk per step instead of `${pad_all:0:n}`: substring
        # expansion is not POSIX, and dash — which is what `sh` is on Ubuntu and
        # in this project's CI — answers it with "Bad substitution".
        pad_step="$pad_step$pad_chunk"
        set -- "$@" -sS -k -o /dev/null -m 6 --connect-timeout 4 $rargs \
          -H "X-Pad: $pad_step" -w '%{http_code}\n' "$url"
        step=$((step + 1))
      done
      local out_all
      local done_n
      out_all=$($to_many "$bin" "$@" 2>&1)
      # curl stops at the first hard error, so the segments that answered are
      # exactly the volume that got through.
      done_n=$(printf '%s\n' "$out_all" | awk '/^[0-9][0-9][0-9]$/ { n++ } END { print n + 0 }')
      if [ "$done_n" -lt "$steps" ]; then
        kb=$(( (done_n + 1) * chunk / 1024 ))
      fi
    else
      # Fallback for a curl without --next: three fixed sizes, no mark.
      local sz
      local pad
      local outp
      local rcp
      for sz in 16KB 24KB 32KB; do
        case "$sz" in 16KB) pad="$pad16" ;; 24KB) pad="$pad24" ;; 32KB) pad="$pad32" ;; esac
        outp=$($to "$bin" -sS -k -o /dev/null $rargs -m 6 --connect-timeout 4 -H "X-Pad: $pad" "$url" 2>&1); rcp=$?
        if [ "$rcp" != 0 ] && [ "$rcp" != 22 ]; then
          case "$rcp:$outp" in
            52:*|56:*|28:*|*:*reset*|*:*timed\ out*|*:*EOF*)
              case "$sz" in 16KB) kb=16 ;; 24KB) kb=24 ;; 32KB) kb=32 ;; esac
              break ;;
          esac
        fi
      done
    fi

    if [ -n "$kb" ]; then
      # Below the window the session died for its own reasons, not because a
      # volume was reached — that is a different verdict and a different advice.
      if [ "$kb" -lt 12 ]; then
        printf 'T16\t%s\t%s\t%s\t%s\tearly\t%sKB\n' "$idx" "$provider" "$ip" "$port" "$kb"
      else
        printf 'T16\t%s\t%s\t%s\t%s\tdetected\t%sKB\n' "$idx" "$provider" "$ip" "$port" "$kb"
        record_tcp16_detection "$provider" "$ip" "${kb}KB"
      fi
      idx=$((idx + 1))
      continue
    fi

    local ms
    ms=$(awk -v t="${out0:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || echo 0)
    printf 'T16\t%s\t%s\t%s\t%s\tclean\t%sms\n' "$idx" "$provider" "$ip" "$port" "$ms"
    idx=$((idx + 1))
  done
}

# ------------------------------------------------- white SNI per operator (test 4)
# A filter often cuts a foreign name while letting a domestic one through. This
# finds, for every blocked operator, the names its filter does not cut, so the
# fake in a strategy can carry one of those instead of a name that never survives.
#
# The operator is the first token of the provider name before `_`
# (`Hetzner_Cloud_2_HE-03` -> `Hetzner`), which the list already carries — no new
# data is needed to group targets by AS.
wl_as_key() { # <provider> -> operator
  printf '%s' "${1%%_*}"
}

_wl_base() { # <bin> <to> <ip> <pad> -> clean | detected | tls | unreachable
  local bin="$1" to="$2" ip="$3" pad="$4" out rc
  out=$($to "$bin" -sS -k -o /dev/null -m 5 --connect-timeout 4 -w '%{http_code}' "https://$ip/" 2>&1)
  rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 22 ]; then
    # Same split as the TCP16 tab: a TLS-layer kill is a block, anything else is
    # the operator not answering at all.
    case "$rc" in
      35|51|58|59|60|77) printf 'tls' ;;
      *) printf 'unreachable' ;;
    esac
    return 0
  fi
  # One 20 KB request, not the five-step run of the TCP16 tab: the search needs
  # only "blocked or not", not the kilobyte of the cut, and this is six times
  # cheaper per target.
  out=$($to "$bin" -sS -k -o /dev/null -m 6 --connect-timeout 4 -H "X-Pad: $pad" -w '%{http_code}' "https://$ip/" 2>&1)
  rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 22 ]; then
    printf 'detected'
    return 0
  fi
  printf 'clean'
}

_wl_try() { # <bin> <to> <ip> <sni> <pad> -> "ok <ms>" | "connect <rc>" | "cut <rc>"
  local bin="$1" to="$2" ip="$3" sni="$4" pad="$5" url rargs out rc ms
  if [ -n "$sni" ]; then
    rargs="--resolve $sni:443:$ip"
    url="https://$sni/"
  else
    # No name means no SNI extension at all, which is exactly what step 0 wants.
    url="https://$ip/"
  fi
  # Every attempt carries the same volume as the baseline. A bare handshake would
  # pass on a transfer-window filter — small requests are exactly what it lets
  # through — and then "no SNI" would be reported as a working name for every
  # operator on earth.
  out=$($to "$bin" -sS -k -o /dev/null -m 6 --connect-timeout 4 $rargs -H "X-Pad: $pad" -w '%{time_total}' "$url" 2>&1)
  rc=$?
  case "$rc" in
    0|22)
      ms=$(awk -v t="${out:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || :)
      printf 'ok %s' "${ms:-0}" ;;
    # 7 = refused, 28 = the connect timeout above. Nothing answered the SYN, so
    # this says nothing about the name — it is the ban signal the caller looks for.
    7|28) printf 'connect %s' "$rc" ;;
    # A handshake or a transfer that died is the filter still standing in the way.
    # It is also what a server says when it does not host the name, which is why
    # a pool that never passes reads as "не найдено", not as "не заблокировано".
    *) printf 'cut %s' "$rc" ;;
  esac
}

_wl_batch() { # <bin> <to> <ip> <pad> <name>... -> "name<TAB>verdict", stops at 3 successes
  local bin="$1" to="$2" ip="$3" pad="$4"
  shift 4
  local name r ok=0
  # Sequential on purpose: eight connections at once to one operator is how you
  # earn the rate limit that makes the rest of the batch useless.
  for name in "$@"; do
    r=$(_wl_try "$bin" "$to" "$ip" "$name" "$pad")
    printf '%s\t%s\n' "$name" "$r"
    case "$r" in
      ok*) ok=$((ok + 1)); [ "$ok" -ge 3 ] && break ;;
    esac
  done
}

cmd_probe_whitelist() {
  local tool kind bin to=""
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "curl" ] || return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 12"

  local cand_file="$LISTS_DIR/whitelist_sni.list"
  local cands=""
  if [ -f "$cand_file" ]; then
    cands=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$cand_file" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
  fi
  cands="${cands% }"
  local cand_n=0
  [ -n "$cands" ] && cand_n=$(printf '%s\n' "$cands" | awk '{ n += NF } END { print n + 0 }')

  local targets=""
  [ -f "$LISTS_DIR/tcp16.list" ] && targets=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LISTS_DIR/tcp16.list" 2>/dev/null | tr -d '\r')
  [ -n "$targets" ] || return 0

  mkdir -p "$STATE_DIR"
  local pad
  pad=$(printf '%*s' 20480 '' | tr ' ' 'a')

  # Baseline over the 443 targets. A file, not a pipe: the loop below keeps
  # counters, and a pipeline would run it in a subshell where they are lost.
  local tf="$STATE_DIR/wl.targets.$$"
  local pf="$STATE_DIR/wl.plan.$$"
  printf '%s\n' "$targets" > "$tf"
  : > "$pf"
  local provider ip port sni st
  while IFS='|' read -r provider ip port sni; do
    [ -n "$provider" ] || continue
    [ -n "$ip" ] || continue
    [ "${port:-443}" = "443" ] || continue
    st=$(_wl_base "$bin" "$to" "$ip" "$pad")
    printf '%s\t%s\t%s\t%s\n' "$(wl_as_key "$provider")" "$provider" "$ip" "$st" >> "$pf"
  done < "$tf"
  rm -f "$tf"

  # One row per operator: how many targets it has, how many are blocked, whether
  # any of them died at the handshake, and the first blocked one to search on.
  # `-` stands in for an empty field — `read` splits on tab, and tab is IFS
  # whitespace, so a genuinely empty column would collapse and shift the rest.
  local gf="$STATE_DIR/wl.groups.$$"
  awk -F'\t' '
    { as = $1
      if (!(as in seen)) { seen[as] = 1; order[++n] = as }
      total[as]++
      if ($4 == "detected" || $4 == "tls") {
        blocked[as]++
        if ($4 == "tls") tlsn[as]++
        if (!(as in bip)) { bip[as] = $3; bprov[as] = $2 }
      }
    }
    END {
      for (i = 1; i <= n; i++) {
        as = order[i]
        printf "%s\t%d\t%d\t%d\t%s\t%s\n", as, total[as], blocked[as] + 0, tlsn[as] + 0,
          (as in bip ? bip[as] : "-"), (as in bprov ? bprov[as] : "-")
      }
    }' "$pf" > "$gf"
  rm -f "$pf"

  local idx=0 n_as=0 n_blocked=0 n_ok=0
  local as_total as_blocked as_tls as_ip as_prov
  local verdict detail tried r out okn nbn connn names batch_n batch_names name i
  while IFS="$(printf '\t')" read -r as as_total as_blocked as_tls as_ip as_prov; do
    [ -n "$as" ] || continue
    n_as=$((n_as + 1))
    if [ "$as_blocked" -eq 0 ]; then
      printf 'WL\t%s\t%s\t-\t-\tclean\t%s\n' "$idx" "$as" "$as_total"
      idx=$((idx + 1))
      continue
    fi
    n_blocked=$((n_blocked + 1))

    # A volume filter cuts by bytes, not by name, so no SNI can rescue it: the
    # search would spend the pool to learn what the baseline already said. Those
    # operators get their own verdict — the advice for them is segmentation, not
    # a fake name.
    if [ "$as_tls" -eq 0 ]; then
      printf 'WL\t%s\t%s\t%s\t%s\tvolume\t%s\n' "$idx" "$as" "$as_prov" "$as_ip" "$as_blocked"
      idx=$((idx + 1))
      continue
    fi

    if [ "$cand_n" -eq 0 ]; then
      printf 'WL\t%s\t%s\t%s\t%s\tnone\t0\n' "$idx" "$as" "$as_prov" "$as_ip"
      idx=$((idx + 1))
      continue
    fi

    # No "step 0, empty SNI" here on purpose: the baseline already sent a request
    # without a name to this very address, and its `tls` verdict is what selected
    # the operator. Repeating it would measure the same thing twice and could only
    # ever agree.
    verdict=""
    detail=""
    tried=0
    batch_n=0
    batch_names=""
    i=0
    for name in $cands; do
      i=$((i + 1))
      batch_names="$batch_names $name"
      batch_n=$((batch_n + 1))
      # A batch runs when it is full, or when the pool is exhausted.
      if [ "$batch_n" -lt 8 ] && [ "$i" -lt "$cand_n" ]; then continue; fi
      out=$(_wl_batch "$bin" "$to" "$as_ip" "$pad" $batch_names)
      okn=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^ok/ { n++ } END { print n + 0 }')
      nbn=$(printf '%s\n' "$out" | awk 'NF >= 2 { n++ } END { print n + 0 }')
      connn=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^connect/ { n++ } END { print n + 0 }')
      tried=$((tried + nbn))
      if [ "$okn" -gt 0 ]; then
        names=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^ok/ { printf "%s%s", (n++ ? ", " : ""), $1 }')
        verdict="found"
        detail="$names"
        break
      fi
      if [ "$nbn" -gt 0 ] && [ "$connn" -eq "$nbn" ]; then
        # Every attempt died before the handshake: the operator is rate-limiting
        # us, and pushing further only deepens the ban.
        verdict="banned"
        break
      fi
      batch_names=""
      batch_n=0
    done
    [ -n "$verdict" ] || verdict="none"
    case "$verdict" in
      found) n_ok=$((n_ok + 1)) ;;
      *) detail="$tried" ;;
    esac
    printf 'WL\t%s\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$as" "$as_prov" "$as_ip" "$verdict" "$detail"
    idx=$((idx + 1))
  done < "$gf"
  rm -f "$gf"

  # Denominator for the verdict card: "no rows" alone cannot tell "nothing was
  # blocked" from "nothing was measured".
  printf 'WL_SUM\t%s\t%s\t%s\n' "$n_as" "$n_blocked" "$n_ok"
}

# All A records for a name as the encrypted resolvers see them. DoH only: the
# system resolver is the very thing under test, so it must not decide the truth
# a substituted answer is judged against.
doh_truth_ips() { # <domain> <curl_bin> [timeout_prefix] -> one IPv4 per line
  local host="$1" bin="$2" to="$3" resp
  [ -n "$bin" ] || return 1
  resp=$($to "$bin" -s -m 5 --connect-timeout 3 "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null)
  [ -n "$resp" ] || resp=$($to "$bin" -s -k -m 5 --connect-timeout 3 --resolve "dns.google:443:8.8.8.8" "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null)
  [ -n "$resp" ] || resp=$($to "$bin" -s -k -m 5 --connect-timeout 3 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=${host}&type=A" 2>/dev/null)
  [ -n "$resp" ] || return 1
  printf '%s\n' "$resp" | tr ',' '\n' |
    sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p'
}

nslookup_ips() { # stdin nslookup output -> its address records
  awk '/^Name:/ { seen = 1; next }
       seen && /^Address/ {
         for (i = 1; i <= NF; i++)
           if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i
       }'
}

# What a resolver said, before anything is judged: a transport failure, a
# denied name, or an answer whose addresses come from nslookup_ips.
dns_udp_status() { # <nslookup_output> <rc> -> timeout | nxdomain | answered
  local out="$1" rc="$2"
  if [ "$rc" != 0 ] ||
     printf '%s\n' "$out" | grep -qi -e 'timed out' -e 'no servers could be reached' -e 'connection refused'; then
    printf 'timeout'
    return 0
  fi
  case "$out" in
    *NXDOMAIN*|*nxdomain*) printf 'nxdomain'; return 0 ;;
  esac
  printf 'answered'
}

# The verdict a resolver earns against the truth the encrypted resolvers gave:
# ok | stub | nxdomain | empty | timeout | unknown. Everything but `ok` is a
# replaced answer, and the kind says what the interception looks like — a
# denied name, a NOERROR without an address, a stub address and plain silence
# are four different behaviours, and one number would hide which one is in
# front of the user.
dns_judge_ips() { # <status> <ips space separated> <truth_ips space separated>
  local status="$1" ips="$2" truth="$3" ip
  case "$status" in
    timeout) printf 'timeout'; return 0 ;;
    nxdomain) printf 'nxdomain'; return 0 ;;
  esac
  [ -n "$ips" ] || { printf 'empty'; return 0; }
  [ -n "$truth" ] || { printf 'unknown'; return 0; }
  for ip in $ips; do
    case " $truth " in *" $ip "*) printf 'ok'; return 0 ;; esac
  done
  printf 'stub'
}

dns_answer_kind() { # <nslookup_output> <rc> <truth_ips space separated>
  dns_judge_ips "$(dns_udp_status "$1" "$2")" \
    "$(printf '%s\n' "$1" | nslookup_ips | tr '\n' ' ')" "$3"
}

# One resolver, one row. Runs as a background subshell that only collects and
# writes a single tab-separated line: nothing is judged here, because the truth
# a UDP answer is measured against is produced by these very DoH probes.
_dns_probe_row() { # <idx> <name> <ip> <doh> <dot> — reads the caller's locals
  local idx="$1" name="$2" ip="$3" doh="$4" dot="$5"
  local out rc
  local udp_live="skip" udp_status="timeout" udp_ips=""
  local doh_state="none" doh_ips="" dot_state="none"

  if [ -n "$ns_cmd" ]; then
    out=$($to $ns_cmd vk.ru "$ip" 2>&1); rc=$?
    if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -qi -e 'timed out' -e 'no answer' -e 'connection refused'; then
      udp_live="ok"
    else
      udp_live="fail"
    fi
    # The blocked name: this answer is the one that gets judged, and its
    # addresses are kept as text because the judging pass runs later.
    out=$($to $ns_cmd "$blocked" "$ip" 2>&1); rc=$?
    udp_status=$(dns_udp_status "$out" "$rc")
    udp_ips=$(printf '%s\n' "$out" | nslookup_ips | tr '\n' ' ')
    udp_ips="${udp_ips% }"
  fi

  # DoH asks the blocked name too, so its answer can serve as the truth. A
  # resolver that filters the name (AdGuard Family and the like) still counts as
  # answering — it just contributes no addresses.
  if [ -n "$doh" ] && [ "$kind" = "curl" ]; then
    out=$($to "$bin" -s -m 4 -H 'accept: application/dns-json' "$doh?name=${blocked}&type=A" 2>&1); rc=$?
    if [ "$rc" = 0 ] && printf '%s' "$out" | grep -q '"Status"'; then
      doh_state="ok"
      doh_ips=$(printf '%s\n' "$out" | tr ',' '\n' |
        sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p' | tr '\n' ' ')
      doh_ips="${doh_ips% }"
    else
      doh_state="fail"
    fi
  fi

  # DoT (TLS, port 853). A DoT server speaks length-prefixed DNS, not HTTP, so
  # the handshake completing and curl then failing with 52/56 is a success:
  # what the probe measures is whether 853 survives the network, not whether
  # the server answers HTTP.
  if [ -n "$dot" ] && [ "$kind" = "curl" ]; then
    local dot_host="$dot" dot_args=""
    if [ "$dot" = "-" ]; then
      # `-` used to mean "SNI = the IP", but an IP literal carries no SNI at
      # all, and a DoT server serving several names answers an unnamed client
      # with unrecognized_name — a false "853 is blocked". The DoH host on the
      # same line is the name that certificate actually covers.
      dot_host=$(printf '%s' "$doh" | sed 's#^[a-z]*://##; s#/.*##; s#:[0-9]*$##')
      [ -n "$dot_host" ] || dot_host="$ip"
    fi
    if [ "$dot_host" != "$ip" ]; then dot_args="--resolve $dot_host:853:$ip"; fi
    # With a trust store the chain is verified, so an intercepted 853 shows up
    # as a foreign certificate instead of passing as healthy. Without one `-k`
    # stays: a missing local store is not a finding about the network.
    local verify="-k"
    [ -n "$ca_args" ] && verify="$ca_args"
    out=$($to "$bin" -sS $verify -m 3 --connect-timeout 3 $dot_args -o /dev/null "https://$dot_host:853/" 2>&1); rc=$?
    if [ "$rc" = 4 ] && [ -n "$ca_args" ]; then
      # this curl cannot read a hashed directory — fall back to the old probe
      out=$($to "$bin" -sS -k -m 3 --connect-timeout 3 $dot_args -o /dev/null "https://$dot_host:853/" 2>&1); rc=$?
    fi
    case "$rc" in
      0|52|56) dot_state="ok" ;;
      60) dot_state="mitm" ;;
      35)
        case "$out" in
          *"unable to get local issuer"*|*"unable to get issuer"*) dot_state="no_ca" ;;
          *self-signed*|*"self signed"*) dot_state="mitm" ;;
          *) dot_state="fail" ;;
        esac ;;
      *) dot_state="fail" ;;
    esac
  fi

  # `-` stands for an empty address list: `read` splits on tab, and tab is IFS
  # whitespace, so a genuinely empty field would collapse and shift every column
  # after it.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$idx" "$name" "$ip" "$udp_live" "$udp_status" "${udp_ips:--}" "$doh_state" "${doh_ips:--}" "$dot_state" \
    > "$raw_dir/$idx"
}

cmd_probe_dns() {
  local tool
  local kind
  local bin
  local to=""
  local ns_cmd=""
  local b
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "none" ] && return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  if command -v nslookup >/dev/null 2>&1; then
    ns_cmd="nslookup"
  else
    for b in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox "$(command -v busybox 2>/dev/null)"; do
      [ -n "$b" ] && [ -x "$b" ] && "$b" nslookup --help >/dev/null 2>&1 && { ns_cmd="$b nslookup"; break; }
    done
  fi

  local servers=""
  if [ -f "$LISTS_DIR/probe_dns.list" ]; then
    servers=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LISTS_DIR/probe_dns.list" 2>/dev/null | tr -d '\r')
  fi
  [ -z "$servers" ] && servers="Google|8.8.8.8|https://dns.google/dns-query|dns.google
Cloudflare_IP|1.1.1.1|https://1.1.1.1/dns-query|one.one.one.one
Quad9|9.9.9.9|https://dns.quad9.net/dns-query|dns.quad9.net
AdGuard|94.140.14.14|https://dns.adguard-dns.com/dns-query|dns.adguard-dns.com
Yandex|77.88.8.8|https://common.dot.dns.yandex.net/dns-query|common.dot.dns.yandex.net"

  local blocked="rutracker.org"
  # Android ships its roots as a hashed directory, not a bundle, and that is the
  # layout curl's --capath expects. On the device this turns the DoT probe from
  # "did 853 answer anything" into "did it answer with the resolver's own
  # certificate".
  local ca_args=""
  [ -d /system/etc/security/cacerts ] && ca_args="--capath /system/etc/security/cacerts"
  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  local raw_dir="$work_dir/dns.$$"
  local srv_file="$work_dir/dns_servers.$$"
  mkdir -p "$work_dir" 2>/dev/null
  rm -rf "$raw_dir"
  mkdir -p "$raw_dir" 2>/dev/null
  printf '%s\n' "$servers" > "$srv_file"

  # Phase A — eight resolvers at a time, each on its own three connections. The
  # sweep costs one resolver's worst case per batch instead of one per resolver,
  # which is what kept the whole tab from fitting in the interface's budget.
  local idx=0
  local batch=0
  local name
  local ip
  local doh
  local dot
  while IFS='|' read -r name ip doh dot; do
    case "$name" in ''|'#'*) continue ;; esac
    [ -n "$ip" ] || continue
    ( _dns_probe_row "$idx" "$name" "$ip" "$doh" "$dot" ) &
    PROBE_WORKERS="${PROBE_WORKERS:-} $!"
    batch=$((batch + 1))
    if [ "$batch" -ge 8 ]; then
      wait
      PROBE_WORKERS=""
      batch=0
    fi
    idx=$((idx + 1))
  done < "$srv_file"
  wait
  PROBE_WORKERS=""
  rm -f "$srv_file"

  # The truth: what the encrypted resolvers of this run answered for the blocked
  # name, fake-IPs aside. Asking Google directly is only a fallback for a run
  # that measured nothing — on a filtered line Google is the first thing to go
  # dark, which is exactly when the fallback is needed and exactly when it
  # cannot answer.
  local truth
  truth=$(cat "$raw_dir"/* 2>/dev/null | awk -F'\t' '
    NF >= 8 {
      n = split($8, a, " ")
      for (i = 1; i <= n; i++)
        if (a[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[i] !~ /^198\.1[89]\./) print a[i]
    }' | sort -u | tr '\n' ' ')
  truth="${truth% }"
  if [ -z "$truth" ]; then
    truth=$(doh_truth_ips "$blocked" "$bin" "$to" 2>/dev/null | tr '\n' ' ')
    truth="${truth% }"
  fi
  # One space-separated line, so the count is fields, not records.
  local truth_n
  truth_n=$(printf '%s\n' "$truth" | awk '{ n += NF } END { print n + 0 }')
  printf 'DNS_TRUTH\t%s\t%s\n' "$([ "$truth_n" -gt 0 ] && echo measured || echo none)" "$truth_n"

  # Phase B — judge in list order, so the rows read like the file.
  local i=0
  local r_idx
  local r_name
  local r_ip
  local r_live
  local r_status
  local r_ips
  local r_doh
  local r_dohips
  local r_dot
  local subst
  local detail
  local sub_ip
  while [ -f "$raw_dir/$i" ]; do
    IFS="$(printf '\t')" read -r r_idx r_name r_ip r_live r_status r_ips r_doh r_dohips r_dot < "$raw_dir/$i"
    [ "$r_ips" = "-" ] && r_ips=""
    subst=$(dns_judge_ips "$r_status" "$r_ips" "$truth")
    sub_ip="${r_ips%% *}"
    detail="OK"
    case "$subst" in
      stub) detail="STUB ($sub_ip)" ;;
      nxdomain) detail="NXDOMAIN" ;;
      empty) detail="EMPTY" ;;
      timeout) detail="TIMEOUT" ;;
    esac
    case "$sub_ip" in
      198.18.*|198.19.*)
        # A proxy answering in the resolver's place is a substituted answer by
        # definition, so this one needs no truth to be called what it is.
        case "$subst" in ok|unknown|empty) subst="stub" ;; esac
        detail="Fake-IP ($sub_ip)" ;;
    esac
    # НСДИ и MSK-IX фильтруют по закону: это не перехват провайдера, поэтому
    # подмена у них помечается отдельно и в предупреждение не идёт.
    case "$r_name" in
      *MSK-IX*|*НСДИ*)
        case "$subst" in stub|nxdomain|empty) subst="filtered" ;; esac ;;
    esac
    printf 'DNS\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$r_idx" "$r_name" "$r_ip" "$r_live" "$r_doh" "$r_dot" "$subst" "$detail"
    i=$((i + 1))
  done
  rm -rf "$raw_dir"
}

cmd_probe_tg() {
  local tool
  local kind
  local bin
  local to=""
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "none" ] && return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  local dcs=""
  if [ -f "$LISTS_DIR/probe_tg.list" ]; then
    dcs=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LISTS_DIR/probe_tg.list" 2>/dev/null | tr -d '\r')
  fi
  [ -z "$dcs" ] && dcs="DC1|149.154.175.53|443
DC2|149.154.167.51|443
DC3|149.154.175.100|443
DC4|149.154.167.91|443
DC5|91.108.56.130|443"

  local idx=0
  local best_media_dc="DC4"
  local best_media_ip="149.154.167.91"
  local min_latency=99999
  local affinity_tmp="$STATE_DIR/tg_aff.$$.tmp"
  : > "$affinity_tmp"
  trap 'rm -f "$affinity_tmp"' EXIT
  trap 'trap - EXIT; rm -f "$affinity_tmp"; exit 130' INT TERM

  printf '%s\n' "$dcs" | while IFS='|' read -r name ip port; do
    if [ -z "$name" ] || [ -z "$ip" ]; then continue; fi
    [ -z "$port" ] && port=443

    local out
    local rc
    local t_ms="0"
    local status="fail"
    if [ "$kind" = "curl" ]; then
      out=$($to "$bin" -s -k -m 5 --connect-timeout 3 -o /dev/null -w "%{time_connect}" "https://$ip:$port/" 2>&1); rc=$?
      if [ "$rc" = 0 ] || [ "$rc" = 52 ] || [ "$rc" = 56 ] || [ "$rc" = 22 ]; then
        t_ms=$(awk -v t="${out:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || echo 0)
        status="ok"
      fi
    else
      local t0
      local t1
      t0=$(uptime_cs)
      out=$($to "$bin" wget -q -T 4 -O /dev/null --no-check-certificate "https://$ip:$port/" 2>&1); rc=$?
      t1=$(uptime_cs)
      if [ "$rc" = 0 ] || printf '%s' "$out" | grep -q 'server returned error'; then
        t_ms=$(uptime_diff_ms "$t0" "$t1")
        status="ok"
      fi
    fi

    if [ "$status" = "ok" ]; then
      printf 'TG\t%s\t%s\t%s\tok\t%sms\n' "$idx" "$name" "$ip" "$t_ms"
    else
      printf 'TG\t%s\t%s\t%s\tfail\ttimeout\n' "$idx" "$name" "$ip"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$ip" "$port" "$status" "$t_ms" >> "$affinity_tmp"
    idx=$((idx + 1))
  done

  local nl="
"
  local af_json="{${nl}  \"updated_at\": $(date +%s 2>/dev/null || echo 0),${nl}  \"dcs\": {${nl}"
  local first=1
  while IFS="$(printf '\t')" read -r d_name d_ip d_port d_status d_latency; do
    [ -z "$d_name" ] && continue
    if [ "$d_name" = "DC4" ] || [ "$d_name" = "DC2" ]; then
      if [ "$d_status" = "ok" ] && [ "${d_latency:-99999}" -lt "$min_latency" ]; then
        min_latency="$d_latency"
        best_media_dc="$d_name"
        best_media_ip="$d_ip"
      fi
    fi
    local is_pm="false"
    [ "$d_name" = "DC4" ] && is_pm="true"
    if [ "$first" = 1 ]; then
      first=0
    else
      af_json="${af_json},${nl}"
    fi
    local safe_name safe_ip safe_status safe_lat
    safe_name=$(json_str "$d_name")
    safe_ip=$(json_str "$d_ip")
    safe_status=$(json_str "$d_status")
    case "$d_port" in ''|*[!0-9]*) d_port=443 ;; esac
    case "$d_latency" in ''|*[!0-9]*) safe_lat=0 ;; *) safe_lat="$d_latency" ;; esac
    af_json="${af_json}    \"$safe_name\": {\"ip\": \"$safe_ip\", \"port\": $d_port, \"status\": \"$safe_status\", \"latency_ms\": $safe_lat, \"primary_media\": $is_pm}"
  done < "$affinity_tmp"
  rm -f "$affinity_tmp"

  local media_spd="N/A"
  if [ "$kind" = "curl" ]; then
    local spd=""
    if spd=$($to "$bin" -s -k -m 8 -o /dev/null -r 0-262144 -w "%{speed_download}" "https://telegram.org/img/Telegram200million.png" 2>/dev/null) && [ -n "$spd" ]; then
      media_spd=$(awk -v s="${spd:-0}" 'BEGIN { printf "%.2f", s / 1048576 }' 2>/dev/null || echo 0)
      printf 'TG_MEDIA\tok\t%s MB/s\n' "$media_spd"
    else
      printf 'TG_MEDIA\tfail\tN/A\n'
    fi
  else
    printf 'TG_MEDIA\tskip\tN/A\n'
  fi

  af_json="${af_json}${nl}  },${nl}  \"primary_media_dc\": \"$(json_str "$best_media_dc")\",${nl}  \"media_speed_mbps\": \"$(json_str "$media_spd")\"${nl}}${nl}"
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s' "$af_json" > "$TG_AFFINITY_FILE" 2>/dev/null
  trap - EXIT INT TERM
  printf 'TG_AFFINITY\t%s\t%s\tprimary_media\t%sms\n' "$best_media_dc" "$best_media_ip" "$min_latency"
}

kill_descendants() { # <pid> — curl runs under subshell probe process
  local p="$1"
  local stat
  local cpid
  local comm
  local st
  local ppid
  local rest
  for stat in /proc/[0-9]*/stat; do
    [ -r "$stat" ] || continue
    read -r cpid comm st ppid rest < "$stat" 2>/dev/null || continue
    [ "$ppid" = "$p" ] && kill_descendants "$cpid"
  done
  kill -TERM "$p" 2>/dev/null || true
}

PROBE_WORKERS=""

_probe_reap_workers() {
  local cw
  for cw in $PROBE_WORKERS; do
    kill_descendants "$cw"
  done
  wait 2>/dev/null || true
  PROBE_WORKERS=""
}

_pid_is_ctl_worker() { # <pid>
  local pid="$1"
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  if [ -r "/proc/$pid/cmdline" ]; then
    case "$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)" in
      *nfqws2-ctl*|*sh*|*bash*|*dash*) ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

cmd_probe_cancel() {
  local p=""
  local sb_pid=""
  if [ -f "$STATE_DIR/probe.pid" ]; then
    p=$(head -n 1 "$STATE_DIR/probe.pid" 2>/dev/null | tr -d '\r')
    if _pid_is_ctl_worker "$p"; then
      pkill -TERM -P "$p" 2>/dev/null || true
      kill_descendants "$p"
    else
      p=""
    fi
    rm -f "$STATE_DIR/probe.pid"
  fi
  if [ -f "$STATE_DIR/smart_bench" ]; then
    sb_pid=$(awk '{print $2; exit}' "$STATE_DIR/smart_bench" 2>/dev/null | tr -d '\r')
    if [ -n "$sb_pid" ] && [ "$sb_pid" != "$p" ] && _pid_is_ctl_worker "$sb_pid"; then
      pkill -TERM -P "$sb_pid" 2>/dev/null || true
      kill_descendants "$sb_pid"
    fi
  fi
  rm -f "$STATE_DIR/smart_bench" "$STATE_DIR/smart_bench.0" "$STATE_DIR/smart_bench.seen"
  if bench_leftovers; then
    bench_purge
  fi
  bench_wakelock_release
  cleanup_probe_app_rule force
  echo OK
}

cmd_check_domain() {
  local raw="$1"
  local d
  d=$(domain_norm "$raw")
  d="${d#www.}"
  case "$d" in
    ''|*[!a-z0-9.-]*)
      echo "INVALID"
      return 1
      ;;
  esac

  local found_lists=""
  local list_name
  local f
  local d_esc
  d_esc=$(printf '%s' "$d" | sed 's/\./\\./g')
  for list_name in user exclude auto probe_bench probe_hosts; do
    f="$LISTS_DIR/$list_name.list"
    [ -f "$f" ] || continue

    if tr -d '\r' < "$f" 2>/dev/null | grep -Eq "^(www\.)?$d_esc$"; then
      found_lists="$found_lists${found_lists:+,}$list_name"
      continue
    fi

    local parent="$d"
    while case "$parent" in *.*) true ;; *) false ;; esac; do
      parent="${parent#*.}"
      case "$parent" in
        *.*)
          local p_esc
          p_esc=$(printf '%s' "$parent" | sed 's/\./\\./g')
          if tr -d '\r' < "$f" 2>/dev/null | grep -Eq "^(www\.)?$p_esc$"; then
            found_lists="$found_lists${found_lists:+,}$list_name"
            break
          fi
          ;;
      esac
    done
  done

  if [ -n "$found_lists" ]; then
    printf 'FOUND\t%s\t%s\n' "$d" "$found_lists"
  else
    printf 'NOT_FOUND\t%s\n' "$d"
  fi
}

domain_norm() {
  printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#[/?:].*##; s/^\*\.//; s/^\.//; s/\.$//'
}
ip_in_ipsets() { # <ip> <file>... -> files containing subnet matching IP (IPv4)
  local ip="$1"
  shift
  awk -v ip="$ip" '
    function n(a,   p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
    BEGIN { x = n(ip) }
    FNR == 1 { found = 0 }
    found || /^[ \t]*(#|$)/ || index($0, ":") { next }
    {
      sub(/[ \t\r].*$/, ""); net = $0; bits = 32
      if ((k = index(net, "/"))) { bits = substr(net, k + 1) + 0; net = substr(net, 1, k - 1) }
      if (net !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
      size = 2 ^ (32 - bits); lo = int(n(net) / size) * size
      if (x >= lo && x < lo + size) { found = 1; print FILENAME "\t" $0 }
    }' "$@" 2>/dev/null
}
cmd_domain_check() {
  local d
  local cand
  local f
  local role
  local used
  local args
  local entry
  local tool
  local kind
  local bin
  local ip=""
  local k
  d=$(domain_norm "$1")
  case "$d" in ''|*[!a-z0-9.-]*|*..*) echo "Некорректный домен" >&2; return 1 ;; esac
# Domain and parent domains: a.b.c -> a.b.c, b.c, c
  cand="$STATE_DIR/domain.cand.$$"; mkdir -p "$STATE_DIR"
  trap 'rm -f "$cand"' EXIT INT TERM
  k="$d"; : > "$cand"
  while :; do printf '%s\n' "$k" >> "$cand"; case "$k" in *.*) k=${k#*.} ;; *) break ;; esac; done

  printf 'MODE\t%s\n' "$(current_mode 2>/dev/null || echo custom)"
  args=$(_startup_args 2>/dev/null)
  used=$(print_safe "$args" | tr ' ' '\n' | awk -F= '
    $1 ~ /^--(hostlist|hostlist-exclude|hostlist-auto|ipset|ipset-exclude)$/ { print substr($1, 3), substr($0, length($1) + 2) }')

# Domain lists: attached to engine vs idle
  for f in "$LISTS_DIR"/*.list; do
    [ -f "$f" ] || continue
    case "${f##*/}" in ipset*|probe_*|apps.list|tcp16.list) continue ;; esac
# Exact domain match without subdomains ('^domain')
    entry=$(tr -d '\r' < "$f" | awk -v d="$d" '
      NR == FNR { c[$0] = 1; next }
      /^\^/ { e = substr($0, 2); if (e == d && length(e) > best) { best = length(e); hit = $0 }; next }
      { e = $0; sub(/^[*.]*/, "", e); if ((e in c) && length(e) > best) { best = length(e); hit = e } }
      END { if (hit != "") print hit }' "$cand" - 2>/dev/null)
    [ -n "$entry" ] || continue
    # exclude.list attached even as empty profile
    role=$(printf '%s\n' "$used" | awk -v f="$f" -v x="$LISTS_DIR/exclude.list" '$2 == f { r = (f == x && $1 == "hostlist") ? "hostlist-exclude" : (r == "hostlist-exclude" ? r : $1) } END {
      if (r == "hostlist") print "host"; else if (r == "hostlist-exclude") print "exclude"; else if (r == "hostlist-auto") print "auto"; else print "idle" }')
    printf 'LIST\t%s\t%s\t%s\n' "${f##*/}" "$role" "$entry"
  done
  rm -f "$cand"
  trap - EXIT INT TERM

  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
# System DNS resolution
  ip=$(ping -c 1 -W 2 "$d" 2>/dev/null | sed -n '1s/^PING [^(]*(\([0-9.]*\)).*/\1/p')
  if [ -n "$ip" ]; then
    printf 'IP\t%s\n' "$ip"
    ip_in_ipsets "$ip" "$LISTS_DIR"/ipset*.list | while IFS='	' read -r f entry; do
      role=$(printf '%s\n' "$used" | awk -v f="$f" -v x="$LISTS_DIR/ipset_exclude.list" '$2 == f { r = (f == x && $1 == "ipset") ? "ipset-exclude" : (r == "ipset-exclude" ? r : $1) } END {
        if (r == "ipset") print "ipset"; else if (r == "ipset-exclude") print "ipset-exclude"; else print "idle" }')
      printf 'LIST\t%s\t%s\t%s\n' "${f##*/}" "$role" "$entry"
    done
  fi

  [ "$kind" = none ] && { echo done; return 0; }
  [ "$kind" = "curl" ] && detect_pq_curve "$bin"
  local dc_tmp="$STATE_DIR/dc_probe.$$"
  rm -f "$dc_tmp".* 2>/dev/null
  setup_probe_app_rule
  trap '_probe_reap_workers; rm -f "$dc_tmp".* 2>/dev/null; cleanup_probe_app_rule' EXIT
  trap 'trap - EXIT; _probe_reap_workers; rm -f "$dc_tmp".* 2>/dev/null; cleanup_probe_app_rule; exit 143' INT TERM
  for k in 1 2 3; do (
    res=$(probe_attempt "$kind" "$bin" "$d")
    printf '%s\n' "$res" > "$dc_tmp.$k"
    printf 'R\t%s\t%s\n' "$k" "$res"
  ) &
    PROBE_WORKERS="$PROBE_WORKERS $!"
  done
  wait
  PROBE_WORKERS=""
  local all_drop=1
  local seen_res=0
  local rline
  for k in 1 2 3; do
    rline=$(cat "$dc_tmp.$k" 2>/dev/null)
    [ -n "$rline" ] && seen_res=1
    case "$rline" in
      fail\ drop|fail\ timeout) ;;
      *) all_drop=0 ;;
    esac
  done
  rm -f "$dc_tmp".* 2>/dev/null
  if [ "$seen_res" = "1" ] && [ "$all_drop" = "1" ] && [ "$kind" = "curl" ]; then
    local real_ip=""
    real_ip=$(resolve_real_ipv4 "$d" "$bin" 2>/dev/null) || real_ip=""
    if [ -n "$real_ip" ] && [ "$real_ip" != "$ip" ]; then
      printf 'REAL_IP\t%s\n' "$real_ip"
    fi
    local disc=""
    disc=$(probe_ip_vs_sni "$d" "$kind" "$bin")
    [ -n "$disc" ] && printf 'DISC\t%s\n' "$disc"
  fi
# Discord WebSocket is stream-based, skip retry
  [ "$kind" = curl ] && [ "$d" != "gateway.discord.gg" ] && printf 'K\t%s\n' "$(probe_keepalive "$bin" "$d")"
  cleanup_probe_app_rule
  trap - EXIT INT TERM
  echo done
}

cmd_page_hosts() { # <url_or_domain> — extract external page resources and test reachability
  local raw="$1"
  local d
  local tool
  local kind
  local bin
  d=$(domain_norm "$raw")
  d="${d#www.}"
  case "$d" in ''|*[!a-z0-9.-]*) echo "INVALID" >&2; return 1 ;; esac
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "none" ] && { echo "NO_PROBE_TOOL" >&2; return 1; }

  local tmp_html="$STATE_DIR/page_hosts.$$.html"
  local tmp_cands="$STATE_DIR/page_hosts.$$.cands"
  rm -f "$tmp_html" "$tmp_cands"

  setup_probe_app_rule
  trap 'rm -f "$tmp_html" "$tmp_cands"; cleanup_probe_app_rule' EXIT
  trap 'trap - EXIT; rm -f "$tmp_html" "$tmp_cands"; cleanup_probe_app_rule; exit 130' INT TERM

  if [ "$kind" = "curl" ]; then
    "$bin" -s -L -k -m 8 -A "Mozilla/5.0 (Linux; Android 14) Chrome/133.0.0.0" "https://$d/" -o "$tmp_html" 2>/dev/null \
      || "$bin" -s -L -k -m 8 -A "Mozilla/5.0 (Linux; Android 14) Chrome/133.0.0.0" "http://$d/" -o "$tmp_html" 2>/dev/null
  fi

  if [ ! -s "$tmp_html" ]; then
    rm -f "$tmp_html" "$tmp_cands"
    cleanup_probe_app_rule
    trap - EXIT INT TERM
    printf 'PAGE_HOSTS_DONE\t0\t0\n'
    return 0
  fi

  awk -v root="$d" '
    {
      line = $0
      while (match(line, /(https?:)?\/\/[a-zA-Z0-9][-a-zA-Z0-9.]*\.[a-zA-Z]{2,}/)) {
        sub_str = substr(line, RSTART, RLENGTH)
        sub(/^(https?:)?\/\//, "", sub_str)
        sub(/\/.*$/, "", sub_str)
        sub(/:[0-9]+$/, "", sub_str)
        sub_str = tolower(sub_str)
        sub(/^www\./, "", sub_str)
        if (sub_str != "" && sub_str != root && sub_str !~ /^[0-9.]+$/ &&
            sub_str !~ /(google-analytics|googletagmanager|yandex\.ru|mc\.yandex|facebook\.com\/tr|doubleclick\.net)/) {
          if (!(sub_str in seen)) {
            seen[sub_str] = 1
            order[++n] = sub_str
            if (n >= 20) break
          }
        }
        line = substr(line, RSTART + RLENGTH)
      }
    }
    END {
      for (i = 1; i <= n; i++) print order[i]
    }
  ' "$tmp_html" > "$tmp_cands"

  rm -f "$tmp_html"

  local total_cands=0
  local blocked_cands=0
  local cand
  local r
  local r_st
  local r_ms
  while IFS= read -r cand; do
    [ -z "$cand" ] && continue
    total_cands=$((total_cands + 1))
    r=$(probe_attempt "$kind" "$bin" "$cand" 3)
    r_st="${r%% *}"
    r_ms="${r#* }"
    if [ "$r_st" = "ok" ]; then
      printf 'PAGE_HOST\t%s\tok\t%s\n' "$cand" "${r_ms:-0}"
    else
      blocked_cands=$((blocked_cands + 1))
      printf 'PAGE_HOST\t%s\tblocked\t%s\n' "$cand" "${r_ms:-fail}"
    fi
  done < "$tmp_cands"

  rm -f "$tmp_cands"
  cleanup_probe_app_rule
  trap - EXIT INT TERM
  printf 'PAGE_HOSTS_DONE\t%s\t%s\n' "$total_cands" "$blocked_cands"
}

cmd_probe_stability() { # [domain] [duration_sec] -> live windowed stability probe (does not stop nfqws2)
  local raw="${1:-www.youtube.com}"
  local dur="${2:-30}"
  local d
  local tool
  local kind
  local bin
  local to=""
  local sleep_sec="${PROBE_STAB_SLEEP:-1}"
  [ -z "$raw" ] && raw="www.youtube.com"
  d=$(domain_norm "$raw")
  case "$d" in
    ''|*[!a-z0-9.-]*|*..*|-*)
      echo "Некорректный домен" >&2
      return 1
      ;;
  esac
  case "$dur" in
    ''|*[!0-9]*) dur=30 ;;
  esac
  [ "$dur" -lt 10 ] && dur=10
  [ "$dur" -gt 120 ] && dur=120
  case "$sleep_sec" in
    ''|*[!0-9]*) sleep_sec=1 ;;
  esac

  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  printf 'tool\t%s\n' "$kind"
  if [ "$kind" = "none" ]; then
    echo "STAB_DONE	no_tool	0	0	0"
    return 0
  fi
  command -v timeout >/dev/null 2>&1 && to="timeout 6"

  mkdir -p "$STATE_DIR"
  echo "$$" > "$STATE_DIR/probe.pid"
  setup_probe_app_rule
  _stab_cleanup() {
    rm -f "$STATE_DIR/probe.pid"
    cleanup_probe_app_rule
  }
  trap '_stab_cleanup' EXIT
  trap 'trap - EXIT; _stab_cleanup; exit 130' INT TERM

  local svc_state="stopped"
  is_running && svc_state="running"
  printf 'STAB_START\t%s\t%s\t%s\n' "$d" "$dur" "$svc_state"

  local url="https://${d}/generate_204"
  local sec=1
  local ok_tot=0
  local fail_tot=0
  local first_fail=0
  local win_ok=0
  local win_fail=0
  local win_start=1
  local out=""
  local rc=0
  local code="000"
  local bytes="0"
  local ttot="0"
  local ms=0

  while [ "$sec" -le "$dur" ]; do
    [ -f "$STATE_DIR/probe.pid" ] || break
    if [ "$kind" = "curl" ]; then
      out=$($to "$bin" -s -k -o /dev/null --max-time 4 --connect-timeout 3 \
        -A 'Mozilla/5.0' -w '%{http_code}\t%{size_download}\t%{time_total}' "$url" 2>/dev/null); rc=$?
      code=$(printf '%s' "$out" | cut -f1)
      bytes=$(printf '%s' "$out" | cut -f2)
      ttot=$(printf '%s' "$out" | cut -f3)
      case "$code" in ''|*[!0-9]*) code="000" ;; esac
      case "$bytes" in ''|*[!0-9]*) bytes="0" ;; esac
      ms=$(awk -v t="${ttot:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || echo 0)
    else
      $to "$bin" wget -q -T 4 -O /dev/null --no-check-certificate "$url" >/dev/null 2>&1; rc=$?
      code=$([ "$rc" = "0" ] && echo "204" || echo "000")
      bytes="0"
      ms="0"
    fi

    if [ "$code" != "000" ] && { [ "$rc" = "0" ] || [ "$rc" = "22" ]; }; then
      ok_tot=$((ok_tot + 1))
      win_ok=$((win_ok + 1))
      printf 'STAB_TICK\t%s\tok\t%s\t%s\t%s\n' "$sec" "$code" "$bytes" "$ms"
    else
      fail_tot=$((fail_tot + 1))
      win_fail=$((win_fail + 1))
      [ "$first_fail" -eq 0 ] && first_fail="$sec"
      printf 'STAB_TICK\t%s\tfail\t%s\t%s\t%s\n' "$sec" "$code" "$bytes" "$ms"
    fi

    if [ $((sec % 10)) -eq 0 ] || [ "$sec" -eq "$dur" ]; then
      printf 'STAB_WIN\t%s-%s\t%s\t%s\n' "$win_start" "$sec" "$win_ok" "$win_fail"
      win_start=$((sec + 1))
      win_ok=0
      win_fail=0
    fi

    sec=$((sec + 1))
    if [ "$sec" -le "$dur" ] && [ "$sleep_sec" -gt 0 ]; then
      sleep "$sleep_sec"
    fi
  done

  local verdict="clean"
  if [ "$fail_tot" -gt 0 ]; then
    if [ "$first_fail" -ge 10 ] && [ "$ok_tot" -gt 0 ]; then
      verdict="adaptive"
    else
      verdict="immediate_fail"
    fi
  fi
  printf 'STAB_DONE\t%s\t%s\t%s\t%s\n' "$verdict" "$ok_tot" "$fail_tot" "$first_fail"

  _stab_cleanup
  trap - EXIT INT TERM
}

cmd_probe_dpi() {
  local mode="${1:-all}"
  local target_domain="${2:-}"
  local tool
  local kind
  local bin
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  printf 'tool\t%s\n' "$kind"
  [ "$kind" = "none" ] && { echo done; return 0; }
  mkdir -p "$STATE_DIR"
  echo "$$" > "$STATE_DIR/probe.pid"
  setup_probe_app_rule
  trap '_probe_reap_workers; rm -f "$STATE_DIR/probe.pid" "$STATE_DIR/probe.hosts.$$"; cleanup_probe_app_rule' EXIT
  trap 'trap - EXIT; _probe_reap_workers; rm -f "$STATE_DIR/probe.pid" "$STATE_DIR/probe.hosts.$$"; cleanup_probe_app_rule; exit 130' INT TERM

  case "$mode" in
    net) cmd_net_info ;;
    web) cmd_probe_all_inner "$kind" "$bin" "$target_domain" ;;
    ru) cmd_probe_all_inner "$kind" "$bin" "$target_domain" "$LISTS_DIR/probe_ru.list" ;;
    tcp16) cmd_probe_tcp16 ;;
    whitelist) cmd_probe_whitelist ;;
    dns) cmd_probe_dns ;;
    tg) cmd_probe_tg ;;
    bench) cmd_bench_strategies "$target_domain" "${3:-}" ;;
    all|*)
      # `whitelist` stays out of `all`: it is a search that runs until it finds a
      # name or exhausts the pool, not a fixed sweep, and on a clean network it
      # has nothing to do but still pays for the baseline.
      cmd_net_info
      cmd_probe_all_inner "$kind" "$bin" "$target_domain"
      cmd_probe_tcp16
      cmd_probe_dns
      cmd_probe_tg
      ;;
  esac

  rm -f "$STATE_DIR/probe.pid"
  cleanup_probe_app_rule
  trap - EXIT INT TERM
  echo done
}

cmd_dpi_distance() {
  local ip
  local net
  local r
  local rule
  [ -x "$HELPER_BIN" ] || { echo skip; return 0; }
  date +%s > "$DPI_TTL_FILE.try"
  ip=$(ping -c 1 -W 2 www.youtube.com 2>/dev/null | sed -n '1s/^PING [^(]*(\([0-9.]*\)).*/\1/p')
  [ -n "$ip" ] || { echo skip; return 0; }
  rule="-m owner --uid-owner 0 -d $ip -j RETURN"
  if is_running; then
    iptables -w -t mangle -I $IPT_GROUP_POST 1 $rule 2>/dev/null || rule=""
  else
    rule=""
  fi
  _dpi_dist_cleanup() {
    [ -n "$rule" ] && iptables -w -t mangle -D $IPT_GROUP_POST $rule 2>/dev/null
  }
  trap '_dpi_dist_cleanup' EXIT
  trap 'trap - EXIT; _dpi_dist_cleanup; exit 130' INT TERM
  r=$("$HELPER_BIN" -ttltrace -ip "$ip" -blocked "$BLOBS_DIR/quic_my_youtube_initial.bin" \
    -open "$BLOBS_DIR/quic_initial.bin" -wait 2s 2>/dev/null)
  trap - EXIT INT TERM
  _dpi_dist_cleanup
  [ -n "$r" ] || { echo skip; return 0; }
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  if printf '%s\n' "$r" | awk -F'\t' -v n="${net:-any}" -v t="$(date +%s)" '{ print n, $1, $2, t }' > "$DPI_TTL_FILE"; then
    rm -f "$DPI_TTL_FILE.try"
  fi
  echo "$r"
}

cmd_googlevideo_discovery() {
  local force="${1:-}"
  local cdn
  local tool
  local kind
  local bin
  local gv_ip=""
  local gv_kind="unknown"
  cdn=$(resolve_googlevideo_cdn "$force")
  printf 'GOOGLEVIDEO_CDN\t%s\n' "$cdn"
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  if [ -n "$cdn" ] && [ "$cdn" != "—" ]; then
    gv_ip=$(resolve_real_ipv4 "$cdn" "$bin" 2>/dev/null) || gv_ip=""
    if [ -n "$gv_ip" ]; then
      gv_kind=$(classify_googlevideo_ip "$gv_ip")
    fi
  fi
  printf 'GOOGLEVIDEO_ORIGIN\t%s\t%s\n' "${gv_ip:-—}" "${gv_kind:-unknown}"
}

cmd_tg_affinity() {
  if [ ! -s "$TG_AFFINITY_FILE" ]; then
    cmd_probe_tg >/dev/null 2>&1
  fi
  if [ -s "$TG_AFFINITY_FILE" ]; then cat "$TG_AFFINITY_FILE"; else echo '{}'; fi
}
