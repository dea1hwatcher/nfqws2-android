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

# Full help includes options for protocols omitted from this build.
# Cache capabilities before starting parallel workers.
_probe_curl_caps() {
  local bin="$1" help_text features
  [ "${PROBE_CAP_BIN:-}" != "$bin" ] || return 0
  PROBE_CAP_BIN="$bin"
  help_text=$("$bin" --help all 2>/dev/null) || help_text=""
  [ -n "$help_text" ] || help_text=$("$bin" --help 2>/dev/null)
  features=$("$bin" --version 2>/dev/null | awk '/^Features:/ {print; exit}')
  PROBE_NEXT=0; PROBE_H1=""; PROBE_H2=""; PROBE_H3=0; PROBE_CURVES=0
  case "$help_text" in *--curves*) PROBE_CURVES=1 ;; esac
  case "$help_text" in *--next*) PROBE_NEXT=1 ;; esac
  case "$help_text" in *--http1.1*) PROBE_H1="--http1.1" ;; esac
  case " $features " in *" HTTP2 "*) case "$help_text" in *--http2*) PROBE_H2="--http2" ;; esac ;; esac
  case " $features " in *" HTTP3 "*) case "$help_text" in *--http3-only*) PROBE_H3=1 ;; esac ;; esac
}

PROBE_PQ_CURVE=""
PROBE_PQ_CHECKED=0
detect_pq_curve() {
  local bin="${1:-curl}"
  [ "${PROBE_PQ_CHECKED:-0}" -eq 1 ] && return 0
  PROBE_PQ_CHECKED=1
  if [ -n "$PROBE_PQ_CURVE" ] || [ "${PROBE_NO_PQ:-0}" = "1" ]; then
    return 0
  fi
  _probe_curl_caps "$bin"
  if [ "$PROBE_CURVES" = 1 ]; then
    PROBE_PQ_CURVE="X25519MLKEM768:X25519"
  fi
  return 0
}

# --version only parses the option. The TLS backend validates the group
# when the connection starts. Retry only a local option/group rejection.
_probe_tls_curl() {
  local bin="$1" out rc
  shift
  if [ -n "$PROBE_PQ_CURVE" ]; then
    out=$($to "$bin" --curves "$PROBE_PQ_CURVE" "$@" 2>&1); rc=$?
    case "$rc:$out" in
      2:*|4:*|59:*|35:*curve*|35:*group*) : ;;
      *) printf '%s' "$out"; return "$rc" ;;
    esac
  fi
  $to "$bin" "$@"
}

uptime_diff_ms() {
  awk -v t0="${1:-0}" -v t1="${2:-0}" 'BEGIN { d = t1 - t0; if (d < 0) d = 0; printf "%.0f", d * 10 }'
}

_redirect_allowed() { # <req_host> <eff_host> -> 0 if same site/sibling/declared exception
  local req_h eff_h rsite="" esite=""
  req_h=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  eff_h=$(printf '%s' "$2" | tr 'A-Z' 'a-z')
  req_h="${req_h#www.}"
  eff_h="${eff_h#www.}"
  [ "$eff_h" = "$req_h" ] && return 0
  case "$eff_h" in *."$req_h") return 0 ;; esac
  case "$req_h" in *."$eff_h") return 0 ;; esac
  case "$req_h" in *.*.*) rsite="${req_h#*.}" ;; esac
  case "$eff_h" in *.*.*) esite="${eff_h#*.}" ;; esac
  if [ -n "$rsite" ] && [ "$rsite" = "$esite" ]; then
    case "$rsite" in
      co.*|com.*|org.*|net.*) : ;;
      *) return 0 ;;
    esac
  fi
  case "$req_h:$eff_h" in
    messenger.com:facebook.com|\
    instagram.com:facebook.com|\
    youtu.be:youtube.com|\
    studio.youtube.com:accounts.google.com|\
    googlevideo.com:google.com|\
    googlevideo.com:video.google.com|\
    mail.ru:login.vk.ru|\
    vkvideo.ru:login.vk.ru|\
    dzen.ru:sso.passport.yandex.ru)
      return 0 ;;
  esac
  return 1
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

  local chrome_ua="Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Mobile Safari/537.36"
  # Navigate headers prevent CDN bot-filters (e.g. Akamai) from answering with a
  # tiny 403 below the ~16 KB cutoff window; Accept-Encoding stays omitted so
  # responses stay uncompressed on the wire.
  case "$proto" in
    1) # Plain HTTP (port 80)
      local url="http://${host}:80${path:-/}"
      if [ "$kind" = "curl" ]; then
        out=$($to "$bin" $lp -sS -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A "$chrome_ua" \
          -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8' \
          -H 'Accept-Language: ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7' \
          -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-User: ?1' -H 'Sec-Fetch-Dest: document' \
          -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' "$url" 2>&1); rc=$?
      fi
      ;;
    2) # TLS 1.2 (port 443)
      local url="https://${target}"
      if [ "$kind" = "curl" ]; then
        if [ "$host" = "gateway.discord.gg" ]; then
          out=$($to "$bin" $lp -sS -k --tlsv1.2 --tls-max 1.2 \
            -H "Upgrade: websocket" -H "Connection: Upgrade" \
            -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
            -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "https://gateway.discord.gg/?v=10&encoding=json" 2>&1); rc=$?
        else
          out=$($to "$bin" $lp -sS -k --tlsv1.2 --tls-max 1.2 -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A "$chrome_ua" \
            -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8' \
            -H 'Accept-Language: ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7' \
            -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-User: ?1' -H 'Sec-Fetch-Dest: document' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
        fi
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' --no-check-certificate "$url" 2>&1); rc=$?
      fi
      ;;
    3) # TLS 1.3 (port 443)
      local url="https://${target}"
      if [ "$kind" = "curl" ]; then
        if [ "${PROBE_PQ_CHECKED:-0}" -eq 0 ]; then
          detect_pq_curve "$bin"
        fi
        if [ "$host" = "gateway.discord.gg" ]; then
          out=$(_probe_tls_curl "$bin" $lp -sS -k --tlsv1.3 \
            -H "Upgrade: websocket" -H "Connection: Upgrade" \
            -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" -H "Sec-WebSocket-Version: 13" \
            -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A 'Mozilla/5.0' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "https://gateway.discord.gg/?v=10&encoding=json" 2>&1); rc=$?
        else
          out=$(_probe_tls_curl "$bin" $lp -sS -k --tlsv1.3 -L --max-redirs "$redir_m" -m "$max_t" --connect-timeout "$conn_t" -o "$tmp_body" -A "$chrome_ua" \
            -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8' \
            -H 'Accept-Language: ru-RU,ru;q=0.9,en-US;q=0.8,en;q=0.7' \
            -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-User: ?1' -H 'Sec-Fetch-Dest: document' \
            -b "$jar" -c "$jar" -w "\nREDIRECT_URL:%{redirect_url}\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "$url" 2>&1); rc=$?
        fi
      else
        out=$($to "$bin" wget -q -T "$max_t" -O "$tmp_body" -U 'Mozilla/5.0' --no-check-certificate "$url" 2>&1); rc=$?
      fi
      ;;
    4) # QUIC / HTTP/3 (UDP 443)
      rm -f "$tmp_body" "$jar"
      local apex="${host#www.}"
      if grep -qFix "$host" "$LISTS_DIR/quic_unsupported.list" 2>/dev/null ||
         grep -qFix "$apex" "$LISTS_DIR/quic_unsupported.list" 2>/dev/null; then
        echo "skip quic_unsupported"
        return
      fi
      [ "$kind" = curl ] && _probe_curl_caps "$bin"
      if [ "$kind" = curl ] && [ "$PROBE_H3" = 1 ]; then
        out=$($to "$bin" $lp -sS -k --http3-only -m 6 --connect-timeout 4 -o /dev/null \
          -A "$chrome_ua" "https://${target}" 2>&1); rc=$?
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

  case "$kind:$proto:$rc" in
    curl:[23]:2|curl:[23]:4)
      rm -f "$tmp_body" "$jar"
      echo 'skip tls_unsupported'
      return ;;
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
    eff_host=$(printf '%s' "$eff_url" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#/.*##; s#:[0-9]*$##')
    if [ -n "$eff_host" ] && ! _redirect_allowed "$host" "$eff_host"; then
      rm -f "$tmp_body" "$jar"
      echo "fail foreign_redir"
      return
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
  if [ "$rc" = 0 ] && [ "$http_code" = "200" ] && [ "$body_sz" -ge 128 ]; then
    case "$host" in
      discord.com|*.discord.com)
        if ! grep -qi 'discord' "$tmp_body" 2>/dev/null; then
          rm -f "$tmp_body" "$jar"
          echo "fail bad_body"
          return
        fi
        ;;
      www.youtube.com|youtube.com|m.youtube.com)
        if ! grep -Eqi '(ytcfg|youtube)' "$tmp_body" 2>/dev/null; then
          rm -f "$tmp_body" "$jar"
          echo "fail bad_body"
          return
        fi
        ;;
    esac
  fi
  rm -f "$tmp_body" "$jar"
  if [ "$http_code" = "451" ]; then
    echo "fail http_451"
    return
  fi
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

  if [ "$body_sz" -ge 12288 ]; then
    case "$kind:$rc" in
      curl:18|curl:28|curl:52|curl:56|*:124|*:143)
        if [ "$body_sz" -le 18432 ]; then
          echo "fail freeze"
          return
        fi
        if [ "$body_sz" -le 36864 ]; then
          echo "fail late_freeze"
          return
        fi
        ;;
    esac
  fi

  case "$kind:$rc:$out" in
    curl:35:*)
      case "$out" in
        *unsupported\ protocol*|*protocol\ version*|*no\ protocols\ available*) echo "fail tls_block" ;;
        *no\ cipher*|*no\ shared\ cipher*|*inappropriate\ fallback*) echo "fail peer_incompat" ;;
        *certificate\ required*|*certificate_required*|*alert\ 116*) echo "fail mtls_required" ;;
        *alert*|*Alert*|*unrecognized_name*|*handshake_failure*) echo "fail tls_alert" ;;
        *wrong\ version*|*record\ overflow*|*illegal\ parameter*|*oversized\ record*|*decode\ error*|*first\ record\ does\ not\ look*|*packet\ length\ too\ long*) echo "fail tls_spoof" ;;
        *Russian\ Trusted*|*Ministry\ of\ Digital*) echo "fail ru_ca" ;;
        *certificate*|*self-signed*|*expired*) echo "fail tls_mitm" ;;
        *) echo "fail tls" ;;
      esac ;;
    curl:60:*)
      case "$out" in
        *Russian\ Trusted*|*Ministry\ of\ Digital*) echo "fail ru_ca" ;;
        *) echo "fail tls_mitm" ;;
      esac ;;
    curl:18:*|curl:52:*|curl:56:*)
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
  if [ "$kind" = curl ]; then
    _probe_curl_caps "$bin"
    detect_pq_curve "$bin"
  fi
  i=0
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    (
      local k=1
      local r=""
      local r2=""
      local r3=""
      local r4=""
      while [ "$k" -le 4 ]; do
        if [ "$kind" = wget ] && [ "$k" = 3 ]; then
          r="skip tls_version_unknown"
        else
          r=$(probe_attempt "$kind" "$bin" "$h" "$k")
        fi
        printf 'R\t%s\t%s\t%s\n' "$i" "$k" "$r"
        case "$k" in
          2) r2="$r" ;;
          3) r3="$r" ;;
          4) r4="$r" ;;
        esac
        k=$((k + 1))
      done

      # Differential report TLS 1.2 vs TLS 1.3
      local st2="${r2%% *}"
      local st3="${r3%% *}"
      local st4="${r4%% *}"
      if [ "$st4" = "ok" ]; then
        printf 'QUIC_STATUS\t%s\t%s\tok\tQUIC (HTTP/3) доступен\n' "$i" "$h"
      elif { [ "$st2" = "ok" ] || [ "$st3" = "ok" ]; } && [ "$st4" = "fail" ]; then
        printf 'QUIC_STATUS\t%s\t%s\tfailed\tQUIC (HTTP/3) недоступен, HTTPS доступен\n' "$i" "$h"
      fi
      if [ "$kind" != curl ] || [ "$st2" = skip ] || [ "$st3" = skip ]; then
        :
      elif [ "$st2" = ok ] && [ "$st3" != ok ]; then
        printf 'TLS_DIFF\t%s\t%s\ttls13_failed\tTLS 1.3: %s\n' "$i" "$h" "${r3#* }"
      elif [ "$st3" = ok ] && [ "$st2" != ok ]; then
        printf 'TLS_DIFF\t%s\t%s\ttls12_failed\tTLS 1.2: %s\n' "$i" "$h" "${r2#* }"
      elif [ "$st2" = ok ] && [ "$st3" = ok ]; then
        printf 'TLS_DIFF\t%s\t%s\tboth_ok\tОба протокола (TLS 1.2 и 1.3) доступны\n' "$i" "$h"
      else
        case "$r2:$r3" in
          *peer_incompat*|*mtls_required*|*dns_fail*|*foreign_redir*|*tls_unsupported*)
            printf 'TLS_DIFF\t%s\t%s\tinconclusive\tНедостаточно данных для сравнения TLS\n' "$i" "$h"
            exit 0 ;;
        esac
        local upper_h
        local r_upper
        upper_h=$(printf '%s' "${h%%/*}" | tr 'a-z' 'A-Z')
        case "$h" in */*) upper_h="$upper_h/${h#*/}" ;; esac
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
            printf 'TLS_DIFF\t%s\t%s\tboth_failed\tНе удалось проверить TLS 1.2 и 1.3\n' "$i" "$h"
          fi
        fi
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

_tcp16_measure_uplink() { # <curl_bin> <pads_file> -> prints per-step budget in sec (6..25)
  local bin="$1"
  local pads_file="$2"
  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  local rate_f="$work_dir/t16.rate.$$"
  local to_r=""
  local out=""
  local budget=6
  command -v timeout >/dev/null 2>&1 && to_r="timeout 8"
  head -n 4 "$pads_file" 2>/dev/null | tr -d '\n' > "$rate_f"
  if [ -s "$rate_f" ]; then
    local url="${NFQWS_T16_RATE_URL:-https://speed.cloudflare.com/__up}"
    out=$($to_r "$bin" -sS -k -m 6 --connect-timeout 4 -H "Expect:" -o /dev/null \
      --data-binary "@$rate_f" -w '%{size_upload}\t%{speed_upload}' "$url" 2>/dev/null || :)
    budget=$(printf '%s\n' "$out" | awk -F'\t' '
      NF >= 2 && $1 ~ /^[0-9]+$/ {
        up = $1 + 0; spd = $2; gsub(/,/, ".", spd); spd = spd + 0
        if (up >= 12288 && spd > 0) {
          b = int((65536 / spd) * 1.5 + 2)
          if (b < 6) b = 6
          if (b > 25) b = 25
          print b
          exit
        }
      }
      END { print 6 }' 2>/dev/null | head -n1)
  fi
  rm -f "$rate_f" 2>/dev/null
  case "$budget" in ''|*[!0-9]*) budget=6 ;; esac
  [ "$budget" -lt 6 ] && budget=6
  [ "$budget" -gt 25 ] && budget=25
  printf '%s' "$budget"
}

_tcp16_download_probe() { # <curl_bin> -> emits T16_DL\t<status>\t<detail>
  local bin="$1"
  local url="${NFQWS_T16_DOWN_URL:-https://speed.cloudflare.com/__down?bytes=1500000}"
  local to_d=""
  local out=""
  local rc=0
  command -v timeout >/dev/null 2>&1 && to_d="timeout 12"
  out=$($to_d "$bin" -sS -k -r 0-262143 -o /dev/null -m 10 --connect-timeout 4 \
    -w '%{http_code}\t%{size_download}\t%{speed_download}' "$url" 2>/dev/null)
  rc=$?
  local parsed
  parsed=$(printf '%s\n' "$out" | awk -F'\t' -v rc="$rc" '
    NF >= 2 && $2 ~ /^[0-9]+$/ {
      code = $1 + 0; sz = $2 + 0; spd = $3; gsub(/,/, ".", spd); spd = spd + 0
      if (rc == 0 && (code == 200 || code == 206) && sz >= 200000) {
        kbps = (spd > 0) ? int(spd * 8 / 1000) : 0
        printf "clean\t%dkbps", kbps
        exit
      }
      if (sz >= 12288 && sz < 81920 && rc != 0) {
        printf "detected\t%dKB", int(sz / 1024)
        exit
      }
      if (sz >= 81920 && rc == 0) {
        kbps = (spd > 0) ? int(spd * 8 / 1000) : 0
        printf "clean\t%dkbps", kbps
        exit
      }
      if (code == 0 || rc == 7 || rc == 28) {
        printf "unreachable\t0KB"
        exit
      }
      printf "early\t%dKB", int(sz / 1024)
      exit
    }' 2>/dev/null)
  if [ -n "$parsed" ]; then
    printf 'T16_DL\t%s\n' "$parsed"
  fi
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

  # 4 KB per step over one keep-alive connection (4..40 KB across 10 steps).
  # Each --next segment sends a fixed ~4 KB random X-Pad header with --http1.1
  # and HEAD (-I): HTTP/2 HPACK would compress repeated padding down to bytes,
  # while growing X-Pad quadratically per step would exceed Android's 128 KiB
  # ARG_MAX and misalign step numbers with bytes transferred on the socket.
  local chunk=4096
  local steps=10
  _probe_curl_caps "$bin"
  local has_next="$PROBE_NEXT" h1_arg="$PROBE_H1"

  # Generate 10 distinct pseudo-random 4096-char ASCII headers once per sweep
  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  local pads_file="$work_dir/t16.pads.$$"
  mkdir -p "$work_dir" 2>/dev/null
  awk -v s="$$" -v n="$steps" -v len="$chunk" 'BEGIN {
    srand(s + 0)
    c = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    pool = ""
    plen = len + n * 80
    for (i = 1; i <= plen; i++) pool = pool substr(c, int(rand() * 62) + 1, 1)
    for (k = 0; k < n; k++) print substr(pool, 1 + k * 79, len)
  }' > "$pads_file"

  local t16_budget=6
  if command -v _tcp16_measure_uplink >/dev/null 2>&1; then
    t16_budget=$(_tcp16_measure_uplink "$bin" "$pads_file")
  fi
  local to_many=""
  command -v timeout >/dev/null 2>&1 && to_many="timeout $((steps * t16_budget + 5))"

  # Fallback fixed-size random buffers for curls without --next
  local pad16 pad24 pad32
  if [ "$has_next" = 0 ]; then
    local p4
    p4=$(head -n1 "$pads_file" 2>/dev/null)
    pad16="$p4$p4$p4$p4"
    pad24="$pad16$p4$p4"
    pad32="$pad24$p4$p4"
  fi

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

    # Step 0: 0KB reachability probe + clean RTT timing
    local out0
    local rc0
    out0=$($to "$bin" -sS -k -I $h1_arg -o /dev/null $rargs -m 5 --connect-timeout 4 -w "%{time_total}" "$url" 2>&1); rc0=$?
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
      local pad_line=""
      while IFS= read -r pad_line; do
        [ -n "$pad_line" ] || continue
        [ "$step" -gt 1 ] && set -- "$@" --next
        set -- "$@" -sS -k -I $h1_arg -o /dev/null -m "$t16_budget" --connect-timeout 4 $rargs \
          -H "X-Pad: $pad_line" -w '%{http_code} %{num_connects}\n' "$url"
        step=$((step + 1))
      done < "$pads_file"
      local out_all
      local done_n rc_many
      out_all=$($to_many "$bin" "$@" 2>/dev/null); rc_many=$?
      # --next continues after errors. Never count 000, a reconnect or an
      # incomplete write-out as evidence for one uninterrupted transfer.
      done_n=$(printf '%s\n' "$out_all" | awk '
        NF != 2 || $1 !~ /^[1-5][0-9][0-9]$/ || $2 !~ /^[0-9]+$/ ||
          (NR == 1 && $2 != 1) || (NR > 1 && $2 != 0) { invalid=1; exit }
        { n++ }
        END { if (invalid) print -1; else print n+0 }')
      if [ "$done_n" -eq "$steps" ] && [ "$rc_many" = 0 ]; then
        :
      elif [ "$done_n" -ge 0 ] && [ "$done_n" -lt "$steps" ] &&
          { [ "$rc_many" = 52 ] || [ "$rc_many" = 56 ] || [ "$rc_many" = 28 ]; }; then
        kb=$(( (done_n + 1) * chunk / 1024 ))
      else
        kb=unknown
      fi
    else
      # Fallback for a curl without --next: three fixed sizes, no mark.
      local sz
      local pad
      local outp
      local rcp
      for sz in 16KB 24KB 32KB; do
        case "$sz" in 16KB) pad="$pad16" ;; 24KB) pad="$pad24" ;; 32KB) pad="$pad32" ;; esac
        outp=$($to "$bin" -sS -k -I $h1_arg -o /dev/null $rargs -m "$t16_budget" --connect-timeout 4 -H "X-Pad: $pad" "$url" 2>&1); rcp=$?
        if [ "$rcp" != 0 ] && [ "$rcp" != 22 ]; then
          case "$rcp:$outp" in
            52:*|56:*|28:*|*:*reset*|*:*timed\ out*|*:*EOF*)
              case "$sz" in 16KB) kb=16 ;; 24KB) kb=24 ;; 32KB) kb=32 ;; esac
              break ;;
            *) kb=unknown; break ;;
          esac
        fi
      done
    fi

    if [ "$kb" = unknown ]; then
      printf 'T16\t%s\t%s\t%s\t%s\tinconclusive\t-\n' "$idx" "$provider" "$ip" "$port"
      idx=$((idx + 1))
      continue
    fi
    if [ -n "$kb" ]; then
      # Below 12 KB the session died before the transfer-window range.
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
  rm -f "$pads_file"
  if command -v _tcp16_download_probe >/dev/null 2>&1; then
    _tcp16_download_probe "$bin"
  fi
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

_wl_base() { # <bin> <to> <ip> <sni> <pad> <h1_arg> -> "<state><TAB><rtt_ms>"
  local bin="$1" to="$2" ip="$3" sni="$4" pad="$5" h1_arg="$6" base_sni rargs url out rc rtt_ms
  base_sni="${sni:-example.com}"
  rargs="--resolve $base_sni:443:$ip"
  url="https://$base_sni/"
  out=$($to "$bin" -sS -k -I $h1_arg -o /dev/null $rargs -m 5 --connect-timeout 4 -w '%{time_total}' "$url" 2>&1)
  rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 22 ]; then
    case "$rc" in
      35|51|58|59|60|77) printf 'tls\t99999\n' ;;
      *) printf 'unreachable\t99999\n' ;;
    esac
    return 0
  fi
  rtt_ms=$(awk -v t="${out:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || :)
  [ -n "$rtt_ms" ] || rtt_ms=0
  out=$($to "$bin" -sS -k -I $h1_arg -o /dev/null $rargs -m 6 --connect-timeout 4 -H "X-Pad: $pad" -w '%{http_code}' "$url" 2>&1)
  rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 22 ]; then
    case "$rc" in
      35|51|58|59|60|77) printf 'tls\t%s\n' "$rtt_ms" ;;
      *) printf 'detected\t%s\n' "$rtt_ms" ;;
    esac
    return 0
  fi
  printf 'clean\t%s\n' "$rtt_ms"
}

_wl_try() { # <bin> <to> <ip> <sni> <pad> <h1_arg> -> "ok <ms>" | "connect <rc>" | "tls <rc>" | "cut <rc>"
  local bin="$1" to="$2" ip="$3" sni="$4" pad="$5" h1_arg="$6" url rargs="" out rc ms
  if [ -n "$sni" ]; then
    rargs="--resolve $sni:443:$ip"
    url="https://$sni/"
  else
    url="https://$ip/"
  fi
  out=$($to "$bin" -sS -k -I $h1_arg -o /dev/null -m 4 --connect-timeout 3 $rargs -H "X-Pad: $pad" -w '%{time_total}' "$url" 2>&1)
  rc=$?
  case "$rc" in
    0|22)
      ms=$(awk -v t="${out:-0}" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || :)
      printf 'ok %s' "${ms:-0}" ;;
    7|28) printf 'connect %s' "$rc" ;;
    35|51|58|59|60|77) printf 'tls %s' "$rc" ;;
    *) printf 'cut %s' "$rc" ;;
  esac
}

_wl_batch() { # <bin> <to> <ip> <pad> <h1_arg> <name>... -> "name<TAB>verdict"
  local bin="$1" to="$2" ip="$3" pad="$4" h1_arg="$5"
  shift 5
  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  local bdir
  bdir=$(mktemp -d "$work_dir/wl_b.XXXXXX" 2>/dev/null || echo "$work_dir/wl_b.$$")
  mkdir -p "$bdir" 2>/dev/null
  local name k=0
  for name in "$@"; do
    (
      local r
      r=$(_wl_try "$bin" "$to" "$ip" "$name" "$pad" "$h1_arg")
      printf '%s\t%s\n' "$name" "$r" > "$bdir/$k"
    ) &
    k=$((k + 1))
  done
  wait
  local j=0
  while [ "$j" -lt "$k" ]; do
    [ -f "$bdir/$j" ] && cat "$bdir/$j"
    j=$((j + 1))
  done
  rm -rf "$bdir"
}

cmd_probe_whitelist() {
  local tool kind bin to=""
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = "curl" ] || return 0
  command -v timeout >/dev/null 2>&1 && to="timeout 10"
  _probe_curl_caps "$bin"
  local h1_arg="$PROBE_H1"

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

  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  mkdir -p "$work_dir" 2>/dev/null
  local pad
  pad=$(awk -v s="$$" 'BEGIN {
    srand(s + 0)
    c = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    out = ""
    for (i = 1; i <= 20480; i++) out = out substr(c, int(rand() * 62) + 1, 1)
    printf "%s", out
  }')

  # Parallel baseline in batches of 8 over the 443 targets.
  local tf="$work_dir/wl.targets.$$"
  local pf="$work_dir/wl.plan.$$"
  local bdir="$work_dir/wl.base.$$"
  rm -rf "$bdir"
  mkdir -p "$bdir" 2>/dev/null
  printf '%s\n' "$targets" > "$tf"
  local provider ip port sni ti=0 b=0
  while IFS='|' read -r provider ip port sni; do
    [ -n "$provider" ] || continue
    [ -n "$ip" ] || continue
    [ "${port:-443}" = "443" ] || continue
    (
      local res st rtt
      res=$(_wl_base "$bin" "$to" "$ip" "$sni" "$pad" "$h1_arg")
      st="${res%%	*}"
      rtt="${res#*	}"
      printf '%s\t%s\t%s\t%s\t%s\n' "$(wl_as_key "$provider")" "$provider" "$ip" "$st" "${rtt:-99999}" > "$bdir/$ti"
    ) &
    PROBE_WORKERS="${PROBE_WORKERS:-} $!"
    b=$((b + 1))
    if [ "$b" -ge 8 ]; then
      wait
      PROBE_WORKERS=""
      b=0
    fi
    ti=$((ti + 1))
  done < "$tf"
  wait
  PROBE_WORKERS=""
  rm -f "$tf"

  : > "$pf"
  local j=0
  while [ "$j" -lt "$ti" ]; do
    [ -f "$bdir/$j" ] && cat "$bdir/$j" >> "$pf"
    j=$((j + 1))
  done
  rm -rf "$bdir"

  # Pick the blocked target with minimum RTT per operator.
  local gf="$work_dir/wl.groups.$$"
  awk -F'\t' '
    { as = $1; rtt = $5 + 0
      if (!(as in seen)) { seen[as] = 1; order[++n] = as }
      total[as]++
      if ($4 == "detected" || $4 == "tls") {
        blocked[as]++
        if ($4 == "tls") tlsn[as]++
        if (!(as in bip) || rtt < brtt[as]) {
          bip[as] = $3; bprov[as] = $2; brtt[as] = rtt
        }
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
  local verdict detail tried out okn nbn connn tls_tries ban_hit all_names batch_n batch_names name i t_as_start t_as_now
  while IFS="$(printf '\t')" read -r as as_total as_blocked as_tls as_ip as_prov; do
    [ -n "$as" ] || continue
    n_as=$((n_as + 1))
    if [ "$as_blocked" -eq 0 ]; then
      printf 'WL\t%s\t%s\t-\t-\tclean\t%s\n' "$idx" "$as" "$as_total"
      idx=$((idx + 1))
      continue
    fi
    n_blocked=$((n_blocked + 1))

    if [ "$cand_n" -eq 0 ]; then
      printf 'WL\t%s\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$as" "$as_prov" "$as_ip" "$([ "$as_tls" -eq 0 ] && echo volume || echo none)" "$([ "$as_tls" -eq 0 ] && echo "$as_blocked" || echo 0)"
      idx=$((idx + 1))
      continue
    fi

    # Search both TLS-blocked AND TCP16-blocked operators (white SNI often bypasses 16KB too).
    verdict=""
    detail=""
    tried=0
    tls_tries=0
    ban_hit=0
    all_names=""
    ok_total=0
    batch_n=0
    batch_names=""
    i=0
    t_as_start=$(date +%s 2>/dev/null || echo 0)
    for name in $cands; do
      i=$((i + 1))
      batch_names="$batch_names $name"
      batch_n=$((batch_n + 1))
      if [ "$batch_n" -lt 5 ] && [ "$i" -lt "$cand_n" ]; then continue; fi
      out=$(_wl_batch "$bin" "$to" "$as_ip" "$pad" "$h1_arg" $batch_names)
      nbn=$(printf '%s\n' "$out" | awk 'NF >= 2 { n++ } END { print n + 0 }')
      connn=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^connect/ { n++ } END { print n + 0 }')
      tried=$((tried + nbn))
      if printf '%s\n' "$out" | grep -q '	tls '; then
        tls_tries=$((tls_tries + 1))
      fi
      local b_oks
      b_oks=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^ok/ { printf "%s%s", (n++ ? ", " : ""), $1 }')
      if [ -n "$b_oks" ]; then
        okn=$(printf '%s\n' "$out" | awk -F'\t' '$2 ~ /^ok/ { n++ } END { print n + 0 }')
        ok_total=$((ok_total + okn))
        all_names="${all_names:+$all_names, }$b_oks"
        if [ "$ok_total" -ge 3 ]; then
          verdict="found"
          detail="$all_names"
          break
        fi
      fi
      if [ "$nbn" -gt 0 ] && [ "$connn" -eq "$nbn" ]; then
        ban_hit=1
        break
      fi
      batch_names=""
      batch_n=0
      t_as_now=$(date +%s 2>/dev/null || echo 0)
      if [ "$t_as_start" -gt 0 ] && [ "$((t_as_now - t_as_start))" -ge 90 ]; then
        break
      fi
    done

    if [ "$ok_total" -gt 0 ]; then
      verdict="found"
      detail="$all_names"
      n_ok=$((n_ok + 1))
    elif [ "$ban_hit" -eq 1 ]; then
      verdict="banned"
      detail="$tried"
    elif [ "$as_tls" -eq 0 ] && [ "$tls_tries" -eq 0 ]; then
      verdict="volume"
      detail="$as_blocked"
    else
      verdict="none"
      detail="$tried"
    fi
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
doh_truth_ips() { # <domain> <curl_bin> [timeout_prefix] [ca_args] -> one IPv4 per line
  local host="$1"
  local bin="$2"
  local to="$3"
  local ca_args="${4:-}"
  local resp=""
  [ -n "$bin" ] || return 1
  resp=$($to "$bin" -fs $ca_args -m 5 --connect-timeout 3 "https://dns.google/resolve?name=${host}&type=A" 2>/dev/null) || resp=""
  if [ -z "$resp" ]; then
    resp=$($to "$bin" -fs $ca_args -m 5 --connect-timeout 3 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=${host}&type=A" 2>/dev/null) || resp=""
  fi
  [ -n "$resp" ] || return 1
  printf '%s\n' "$resp" | tr ',' '\n' |
    sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p'
}

_dns_wire_b64_for() { # <domain> -> RFC 8484 base64url A query
  case "$1" in
    rutracker.org) printf 'AAABAAABAAAAAAAACXJ1dHJhY2tlcgNvcmcAAAEAAQ' ;;
    rutor.info)    printf 'AAABAAABAAAAAAAABXJ1dG9yBGluZm8AAAEAAQ' ;;
    flibusta.is)   printf 'AAABAAABAAAAAAAACGZsaWJ1c3RhAmlzAAABAAE' ;;
    vk.ru)         printf 'AAABAAABAAAAAAAAAnZrAnJ1AAABAAE' ;;
    *)             printf 'AAABAAABAAAAAAAACXJ1dHJhY2tlcgNvcmcAAAEAAQ' ;;
  esac
}

# Parse a DNS response file (RFC 8484 wire message, or application/dns-json fallback).
# Line 1: "RCODE <n>"; remaining lines: IPv4 A records. Fails if body is not valid DNS.
_dns_wire_parse() { # <response_file>
  local f="$1"
  [ -s "$f" ] || return 1
  if grep -q '"Status"' "$f" 2>/dev/null; then
    local st
    st=$(tr ',{}' '\n\n\n' < "$f" | sed -n 's/.*"Status"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | awk 'NR == 1 { print $1; exit }')
    [ -n "$st" ] || return 1
    printf 'RCODE %s\n' "$st"
    tr ',' '\n' < "$f" | sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p'
    return 0
  fi
  (od -An -v -tx1 "$f" 2>/dev/null || od -An -tx1 "$f" 2>/dev/null) | awk '
    BEGIN {
      for (i = 0; i < 16; i++) h[substr("0123456789abcdef", i + 1, 1)] = i
      n = 0
    }
    {
      for (i = 1; i <= NF; i++) {
        tok = tolower($i)
        if (length(tok) == 2 && (substr(tok, 1, 1) in h) && (substr(tok, 2, 1) in h)) {
          b[++n] = h[substr(tok, 1, 1)] * 16 + h[substr(tok, 2, 1)]
        }
      }
    }
    function skip_name(pos,   l) {
      while (pos <= n) {
        l = b[pos]
        if (l == 0) return pos + 1
        if (l >= 192) {
          if (pos + 1 > n) return n + 1
          return pos + 2
        }
        if (l >= 64) return n + 1
        pos += 1 + l
      }
      return n + 1
    }
    END {
      if (n < 12) exit 1
      qr = int(b[3] / 128) % 2
      if (qr != 1) exit 1
      qd = b[5] * 256 + b[6]
      an = b[7] * 256 + b[8]
      if (qd > 10 || an > 64) exit 1
      rcode = b[4] % 16
      print "RCODE " rcode
      if (rcode != 0) exit 0
      p = 13
      for (q = 0; q < qd; q++) {
        p = skip_name(p)
        p += 4
        if (p > n + 1) exit 0
      }
      for (a = 0; a < an; a++) {
        p = skip_name(p)
        if (p + 9 > n) exit 0
        rtype = b[p] * 256 + b[p + 1]
        rclass = b[p + 2] * 256 + b[p + 3]
        rdlen = b[p + 8] * 256 + b[p + 9]
        p += 10
        if (p + rdlen - 1 > n) exit 0
        if (rtype == 1 && rclass == 1 && rdlen == 4) {
          printf "%d.%d.%d.%d\n", b[p], b[p + 1], b[p + 2], b[p + 3]
        }
        p += rdlen
      }
    }'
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
  # nslookup can return nonzero for a valid negative reply.
  case "$out" in *NXDOMAIN*|*nxdomain*) printf 'nxdomain'; return 0 ;; esac
  if [ "$rc" != 0 ] ||
     printf '%s\n' "$out" | grep -qi -e 'timed out' -e 'no servers could be reached' -e 'connection refused'; then
    printf 'timeout'
    return 0
  fi
  printf 'answered'
}

# Compare only domains with a reference, keeping timeouts as transport evidence.
dns_judge_ips() { # <status> <ips space separated> <truth_ips space separated>
  local status="$1" ips="$2" truth="$3" ip
  [ "$status" = timeout ] && { printf 'timeout'; return 0; }
  [ -n "$truth" ] || { printf 'unknown'; return 0; }
  [ "$status" = nxdomain ] && { printf 'nxdomain'; return 0; }
  [ -n "$ips" ] || { printf 'empty'; return 0; }
  for ip in $ips; do
    case " $truth " in *" $ip "*) printf 'ok'; return 0 ;; esac
  done
  printf 'stub'
}

_dns_udp_query_once() { # <to> <ns_cmd> <domain> <ip> -> "<status>|<ips>"
  local to="$1"
  local ns_cmd="$2"
  local dom="$3"
  local ip="$4"
  local out rc st ips
  out=$($to $ns_cmd "$dom" "$ip" 2>&1); rc=$?
  st=$(dns_udp_status "$out" "$rc")
  if [ "$st" = "timeout" ]; then
    out=$($to $ns_cmd "$dom" "$ip" 2>&1); rc=$?
    st=$(dns_udp_status "$out" "$rc")
  fi
  ips=$(printf '%s\n' "$out" | nslookup_ips | tr '\n' ' ')
  ips="${ips% }"
  printf '%s|%s\n' "$st" "${ips:--}"
}

_dns_parsed_ips() { # <parsed_output> -> space-separated IPv4 list or '-'
  local parsed="$1" ips
  [ -n "$parsed" ] || { printf '-'; return 0; }
  ips=$(printf '%s\n' "$parsed" | awk 'NR > 1 && /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print $1 }' | tr '\n' ' ')
  ips="${ips% }"
  printf '%s\n' "${ips:--}"
}

# One resolver, one row. Runs as a background subshell that only collects and
# writes a single tab-separated line: nothing is judged here, because the truth
# a UDP answer is measured against is produced by these very DoH probes.
_dns_transport_failure() {
  case "$1:$2" in
    77:*|*"unable to get local issuer"*|*"unable to get issuer"*) printf no_ca ;;
    60:*|*self-signed*|*"self signed"*|*"certificate expired"*) printf cert ;;
    *) printf fail ;;
  esac
}

_dns_probe_row() { # <idx> <name> <ip> <doh> <dot> — reads the caller's locals
  local idx="$1" name="$2" ip="$3" doh="$4" dot="$5"
  local out rc
  local udp_live="skip"
  local st0="skip" ips0="-" st1="skip" ips1="-" st2="skip" ips2="-"
  local doh_state="none" dohips0="-" dohips1="-" dohips2="-"
  local dot_state="none"

  if [ "$ip" = "-" ]; then
    udp_live="none"
  elif [ -n "$ns_cmd" ]; then
    out=$($to $ns_cmd vk.ru "$ip" 2>&1); rc=$?
    if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -qi -e 'timed out' -e 'no answer' -e 'connection refused'; then
      udp_live="ok"
    else
      out=$($to $ns_cmd gosuslugi.ru "$ip" 2>&1); rc=$?
      if [ "$rc" = 0 ] && ! printf '%s\n' "$out" | grep -qi -e 'timed out' -e 'no answer' -e 'connection refused'; then
        udp_live="ok"
      else
        udp_live="fail"
      fi
    fi
    if [ "$udp_live" = "ok" ]; then
      local qres
      qres=$(_dns_udp_query_once "$to" "$ns_cmd" "rutracker.org" "$ip")
      st0="${qres%%|*}"; ips0="${qres#*|}"
      qres=$(_dns_udp_query_once "$to" "$ns_cmd" "rutor.info" "$ip")
      st1="${qres%%|*}"; ips1="${qres#*|}"
      qres=$(_dns_udp_query_once "$to" "$ns_cmd" "flibusta.is" "$ip")
      st2="${qres%%|*}"; ips2="${qres#*|}"
    else
      out=$($to $ns_cmd rutracker.org "$ip" 2>&1); rc=$?
      st0=$(dns_udp_status "$out" "$rc")
      ips0=$(printf '%s\n' "$out" | nslookup_ips | tr '\n' ' ')
      ips0="${ips0% }"
      [ -n "$ips0" ] || ips0="-"
    fi
  fi

  # Only validated DoH replies may supply the reference.
  if [ -n "$doh" ] && [ "$kind" = "curl" ]; then
    local q0 q1 q2 w0 w1 w2 err_f verify p0 p1 p2
    local do_to="${to_doh:-$to}"
    local use_next="${has_next:-0}"
    q0=$(_dns_wire_b64_for rutracker.org)
    q1=$(_dns_wire_b64_for rutor.info)
    q2=$(_dns_wire_b64_for flibusta.is)
    w0="$raw_dir/${idx}.w0"
    w1="$raw_dir/${idx}.w1"
    w2="$raw_dir/${idx}.w2"
    err_f="$raw_dir/${idx}.err"
    verify="$ca_args"
    if [ "$use_next" -eq 1 ]; then
      $do_to "$bin" -sS $verify $h2_arg -m 5 --connect-timeout 3 -H 'accept: application/dns-message' -o "$w0" "${doh}?dns=${q0}" \
        --next -sS $verify $h2_arg -m 5 --connect-timeout 3 -H 'accept: application/dns-message' -o "$w1" "${doh}?dns=${q1}" \
        --next -sS $verify $h2_arg -m 5 --connect-timeout 3 -H 'accept: application/dns-message' -o "$w2" "${doh}?dns=${q2}" \
        2>"$err_f" >/dev/null
      rc=$?
    else
      local k q path
      rc=0
      : > "$err_f"
      for k in 0 1 2; do
        case "$k" in
          0) q=$q0; path=$w0 ;;
          1) q=$q1; path=$w1 ;;
          2) q=$q2; path=$w2 ;;
        esac
        $to "$bin" -sS $verify $h2_arg -m 5 --connect-timeout 3 -H 'accept: application/dns-message' \
          -o "$path" "${doh}?dns=${q}" 2>>"$err_f" >/dev/null || rc=$?
      done
    fi
    out=$(cat "$err_f" 2>/dev/null)
    p0=$(_dns_wire_parse "$w0" 2>/dev/null || :)
    p1=$(_dns_wire_parse "$w1" 2>/dev/null || :)
    p2=$(_dns_wire_parse "$w2" 2>/dev/null || :)
    rm -f "$w0" "$w1" "$w2" "$err_f"
    if [ -n "$p0$p1$p2" ]; then
      doh_state="ok"
      if [ -z "$p0" ] || [ -z "$p1" ] || [ -z "$p2" ]; then doh_state="partial"; fi
      dohips0=$(_dns_parsed_ips "$p0")
      dohips1=$(_dns_parsed_ips "$p1")
      dohips2=$(_dns_parsed_ips "$p2")
    else
      doh_state=$(_dns_transport_failure "$rc" "$out")
    fi
  fi

  # The batch replaces skip only when it has a result for this resolver.
  [ -n "$dot" ] && dot_state=skip

  # `-` stands for an empty address list: `read` splits on tab, and tab is IFS
  # whitespace, so a genuinely empty field would collapse and shift every column
  # after it.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$idx" "$name" "$ip" "$udp_live" "$st0" "$ips0" "$st1" "$ips1" "$st2" "$ips2" "$doh_state" "$dohips0" "$dohips1" "$dohips2" "$dot_state" \
    > "$raw_dir/row.$idx"
}

# Feed all endpoints to one Android runtime. Batch output is keyed by resolver
# index because TLS sessions finish out of order. Never send HTTP to port 853.
_dns_dot_batch() {
  [ -n "${MODDIR:-}" ] || return 0
  local jar="$MODDIR/bin/pkglist.jar" limit="" id=0 name ip doh host state a b c
  [ -s "$jar" ] || return 0
  command -v app_process >/dev/null 2>&1 || return 0
  command -v timeout >/dev/null 2>&1 && limit="timeout 60"
  while IFS='|' read -r name ip doh host; do
    case "$name" in ''|'#'*) continue ;; esac
    [ -n "$ip" ] || continue
    if [ "$host" = "-" ]; then
      host=${doh#*://}; host=${host%%/*}; host=${host%%:*}
      [ -n "$host" ] || host="$ip"
    fi
    if [ -n "$host" ]; then
      printf '%s\t%s\t%s\n' "$id" "$ip" "$host"
    fi
    id=$((id + 1))
  done < "$srv_file" > "$raw_dir/dot.in"
  [ -s "$raw_dir/dot.in" ] || return 0
  CLASSPATH="$jar" $limit app_process /system/bin com.deathwatcher.DotProbe \
    < "$raw_dir/dot.in" > "$raw_dir/dot.out" 2>/dev/null || :
  while IFS="$(printf '\t')" read -r id state a b c; do
    case "$id" in ''|*[!0-9]*) continue ;; esac
    [ -n "$c" ] || continue
    printf '%s\t%s\t%s\t%s\n' "$state" "$a" "$b" "$c" > "$raw_dir/dot.$id"
  done < "$raw_dir/dot.out"
}

cmd_probe_dns() {
  local tool
  local kind
  local bin
  local to=""
  local to_doh=""
  local ns_cmd=""
  local b
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  if command -v timeout >/dev/null 2>&1; then
    to="timeout 6"
    to_doh="timeout 8"
  fi
  local h2_arg=""
  local has_next=0
  if [ "$kind" = "curl" ]; then
    _probe_curl_caps "$bin"
    h2_arg="$PROBE_H2"
    has_next="$PROBE_NEXT"
  fi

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

  local ca_args=""
  [ -d /system/etc/security/cacerts ] && ca_args="--capath /system/etc/security/cacerts"
  local work_dir="${STATE_DIR:-${TMPDIR:-/tmp}}"
  local raw_dir="$work_dir/dns.$$"
  local srv_file="$raw_dir/servers"
  mkdir -p "$work_dir" 2>/dev/null
  rm -rf "$raw_dir"
  mkdir -p "$raw_dir" 2>/dev/null || return 1
  printf '%s\n' "$servers" > "$srv_file" || return 1

  local idx=0
  local batch=0
  local name
  local ip
  local doh
  local dot dot0 dot1 dot2
  _dns_dot_batch &
  PROBE_WORKERS="${PROBE_WORKERS:-} $!"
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

  # Per-domain truth from live DoH probes (fake-IPs excluded); google/cloudflare fallback if missing.
  local t_all t0 t1 t2
  t0=$(awk -F'\t' 'NF >= 15 { n = split($12, a, " "); for (i=1;i<=n;i++) if (a[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[i] !~ /^198\.1[89]\./) print a[i] }' "$raw_dir"/row.* 2>/dev/null | sort -u | tr '\n' ' ')
  t1=$(awk -F'\t' 'NF >= 15 { n = split($13, a, " "); for (i=1;i<=n;i++) if (a[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[i] !~ /^198\.1[89]\./) print a[i] }' "$raw_dir"/row.* 2>/dev/null | sort -u | tr '\n' ' ')
  t2=$(awk -F'\t' 'NF >= 15 { n = split($14, a, " "); for (i=1;i<=n;i++) if (a[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[i] !~ /^198\.1[89]\./) print a[i] }' "$raw_dir"/row.* 2>/dev/null | sort -u | tr '\n' ' ')
  t0="${t0% }"; t1="${t1% }"; t2="${t2% }"
  if [ "$kind" = curl ]; then
    [ -n "$t0" ] || { t0=$(doh_truth_ips rutracker.org "$bin" "$to" "$ca_args" 2>/dev/null | tr '\n' ' '); t0="${t0% }"; }
    [ -n "$t1" ] || { t1=$(doh_truth_ips rutor.info "$bin" "$to" "$ca_args" 2>/dev/null | tr '\n' ' '); t1="${t1% }"; }
    [ -n "$t2" ] || { t2=$(doh_truth_ips flibusta.is "$bin" "$to" "$ca_args" 2>/dev/null | tr '\n' ' '); t2="${t2% }"; }
  fi
  t_all=$(printf '%s %s %s\n' "$t0" "$t1" "$t2" | tr ' ' '\n' | grep '^[0-9]' | sort -u)
  local truth_n
  truth_n=$(printf '%s\n' "$t_all" | awk '/^[0-9]/ { n++ } END { print n + 0 }')
  local coverage=none
  if [ -n "$t0" ] && [ -n "$t1" ] && [ -n "$t2" ]; then coverage=measured
  elif [ "$truth_n" -gt 0 ]; then coverage=partial; fi
  printf 'DNS_TRUTH\t%s\t%s\n' "$coverage" "$truth_n"

  # Phase B — judge in list order across the blocked domains.
  local i=0
  local r_idx r_name r_ip r_live st0 ips0 st1 ips1 st2 ips2 r_doh d0 d1 d2 r_dot
  local subst detail sub_ip has_ok has_unk has_to w_fake w_stub w_nxd w_emp k sk ipk tk s_k
  while [ -f "$raw_dir/row.$i" ]; do
    IFS="$(printf '\t')" read -r r_idx r_name r_ip r_live st0 ips0 st1 ips1 st2 ips2 r_doh d0 d1 d2 r_dot < "$raw_dir/row.$i"
    if [ "$r_dot" = skip ] && [ -s "$raw_dir/dot.$i" ]; then
      IFS="$(printf '\t')" read -r r_dot dot0 dot1 dot2 < "$raw_dir/dot.$i"
      printf 'DNS_DOT\t%s\t%s\t%s\t%s\n' "$r_idx" "$dot0" "$dot1" "$dot2"
    fi
    has_ok=0; has_unk=0; has_to=0
    if [ "$r_live" != ok ]; then
      subst="unknown"
      detail="-"
    else
      w_fake=""; w_stub=""; w_nxd=0; w_emp=0
      for k in 0 1 2; do
        case "$k" in
          0) sk="$st0"; ipk="$ips0"; tk="$t0" ;;
          1) sk="$st1"; ipk="$ips1"; tk="$t1" ;;
          2) sk="$st2"; ipk="$ips2"; tk="$t2" ;;
        esac
        [ "$sk" = "skip" ] && continue
        [ "$ipk" = "-" ] && ipk=""
        s_k=$(dns_judge_ips "$sk" "$ipk" "$tk")
        sub_ip="${ipk%% *}"
        case "$sub_ip" in
          198.18.*|198.19.*)
            [ -n "$w_fake" ] || w_fake="$sub_ip"
            continue ;;
        esac
        case "$s_k" in
          stub) [ -n "$w_stub" ] || w_stub="$sub_ip" ;;
          nxdomain) w_nxd=1 ;;
          empty) w_emp=1 ;;
          timeout) has_to=$((has_to + 1)) ;;
          unknown) has_unk=$((has_unk + 1)) ;;
          ok) has_ok=$((has_ok + 1)) ;;
        esac
      done
      if [ -n "$w_fake" ]; then
        subst="stub"; detail="Fake-IP ($w_fake)"
      elif [ -n "$w_stub" ]; then
        subst="stub"; detail="STUB ($w_stub)"
      elif [ "$w_nxd" -eq 1 ]; then
        subst="nxdomain"; detail="NXDOMAIN"
      elif [ "$w_emp" -eq 1 ]; then
        subst="empty"; detail="EMPTY"
      elif [ "$has_to" -gt 0 ]; then
        subst="timeout"; detail="TIMEOUT ($has_to/3)"
      elif [ "$has_unk" -gt 0 ] || [ "$has_ok" -lt 3 ]; then
        subst="unknown"; detail="UNKNOWN"
      else
        subst="ok"; detail="OK"
      fi
      case "$r_name" in
        *MSK-IX*|*НСДИ*)
          case "$subst" in stub|nxdomain|empty) subst="filtered" ;; esac ;;
      esac
    fi
    if [ "$r_live" = ok ]; then
      printf 'DNS_COUNTS\t%s\t%s\t%s\t%s\t%s\n' "$r_idx" "$((3 - has_to - has_unk))" "$has_ok" "$has_to" "$has_unk"
    fi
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
  local best_media_dc="" best_media_ip="" min_latency=""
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
      # The DC test measures TCP. A later TLS failure is not a TCP timeout.
      if printf '%s\n' "$out" | awk 'NR==1 && /^[0-9]+([.][0-9]+)?$/ && $1+0>0 {ok=1} END{exit !ok}'; then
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
      printf 'TG\t%s\t%s\t%s\tfail\trc=%s\n' "$idx" "$name" "$ip" "$rc"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$ip" "$port" "$status" "$t_ms" >> "$affinity_tmp"
    idx=$((idx + 1))
  done

  local nl="
"
  while IFS="$(printf '\t')" read -r d_name d_ip d_port d_status d_latency; do
    [ -z "$d_name" ] && continue
    if [ "$d_name" = "DC4" ] || [ "$d_name" = "DC2" ]; then
      if [ "$d_status" = "ok" ] && { [ -z "$min_latency" ] || [ "$d_latency" -lt "$min_latency" ]; }; then
        min_latency="$d_latency"
        best_media_dc="$d_name"
        best_media_ip="$d_ip"
      fi
    fi
  done < "$affinity_tmp"

  local af_json="{${nl}  \"updated_at\": $(date +%s 2>/dev/null || echo 0),${nl}  \"dcs\": {${nl}"
  local first=1
  while IFS="$(printf '\t')" read -r d_name d_ip d_port d_status d_latency; do
    [ -z "$d_name" ] && continue
    local is_pm="false"
    [ "$d_name" = "$best_media_dc" ] && is_pm="true"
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
    spd=$($to "$bin" -s -k -m 8 -o /dev/null -r 0-262143 -w '%{http_code} %{size_download} %{speed_download}' "https://telegram.org/img/Telegram200million.png" 2>/dev/null); rc=$?
    if [ "$rc" = 0 ] && media_spd=$(printf '%s\n' "$spd" | awk '
      NF==3 && ($1==200 || $1==206) && $2+0>0 && $3+0>0 { speed=$3/1048576 }
      END { if (!speed) exit 1; printf "%.3g", speed }'); then
      printf 'TG_MEDIA\tok\t%s MB/s\n' "$media_spd"
    else
      media_spd="N/A"
      printf 'TG_MEDIA\tfail\tN/A\n'
    fi
  else
    printf 'TG_MEDIA\tskip\tN/A\n'
  fi

  af_json="${af_json}${nl}  },${nl}  \"primary_media_dc\": \"$(json_str "$best_media_dc")\",${nl}  \"media_speed_mbps\": \"$(json_str "$media_spd")\"${nl}}${nl}"
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s' "$af_json" > "$TG_AFFINITY_FILE" 2>/dev/null
  trap - EXIT INT TERM
  if [ -n "$best_media_dc" ]; then
    printf 'TG_AFFINITY\t%s\t%s\tprimary_media\t%sms\n' "$best_media_dc" "$best_media_ip" "$min_latency"
  else
    printf 'TG_AFFINITY\t-\t-\tunknown\t-\n'
  fi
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

# Reserve the shared probe rules for one live controller at a time.
probe_claim() (
  local file="$STATE_DIR/probe.pid" owner
  _uid0_lock_acquire || exit 1
  trap '_uid0_lock_release' EXIT
  if [ -f "$file" ]; then
    owner=$(cat "$file" 2>/dev/null)
    if _pid_is_ctl_worker "$owner"; then
      echo "Уже выполняется проверка" >&2
      exit 1
    fi
  fi
  echo "$$" > "$file"
)

probe_release() (
  local file="$STATE_DIR/probe.pid"
  _uid0_lock_acquire || exit 1
  trap '_uid0_lock_release' EXIT
  if [ "$(cat "$file" 2>/dev/null)" = "${1-$$}" ]; then rm -f "$file"; fi
)

cmd_probe_cancel() {
  local p=""
  local sb_pid=""
  if [ -f "$STATE_DIR/probe.pid" ]; then
    p=$(head -n 1 "$STATE_DIR/probe.pid" 2>/dev/null | tr -d '\r')
    if _pid_is_ctl_worker "$p"; then
      pkill -TERM -P "$p" 2>/dev/null || true
      kill_descendants "$p"
    fi
    probe_release "$p"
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
# Probe first same-origin <script>/<link> asset when landing HTML is <18 KB (SPA shell check).
# Cutoff is reported only if transfer started (>0 B) and died mid-stream before completion.
_probe_same_origin_asset() { # <domain> <curl_bin> -> emits ASSET\t<status>\t<path>\t<bytes>
  local domain="$1"
  local bin="$2"
  local to=""
  local chrome_ua="Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Mobile Safari/537.36"
  local spa_html="$STATE_DIR/spa_html.$$"
  local spa_asset="$STATE_DIR/spa_asset.$$"
  local out=""
  local rc=0
  local html_sz=0
  local eff_url=""
  local asset_line=""
  local kind_tag="script"
  local asset_path=""
  local asset_sz=0
  local acode=""
  local sec_dest="script"
  local accept_hdr="*/*"

  command -v timeout >/dev/null 2>&1 && to="timeout 7"
  if [ "${PROBE_PQ_CHECKED:-0}" -eq 0 ]; then
    detect_pq_curve "$bin"
  fi
  rm -f "$spa_html" "$spa_asset"

  out=$(_probe_tls_curl "$bin" -sS -k -L --max-redirs 3 -m 5 --connect-timeout 3 -o "$spa_html" -A "$chrome_ua" \
    -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
    -H 'Sec-Fetch-Site: none' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document' \
    -w "\nEFFECTIVE_URL:%{url_effective}\nHTTP_CODE:%{http_code}\n" "https://${domain}/" 2>&1); rc=$?

  if [ "$rc" != "0" ] || [ ! -s "$spa_html" ]; then
    rm -f "$spa_html" "$spa_asset"
    return 0
  fi

  html_sz=$(wc -c < "$spa_html" 2>/dev/null | tr -d ' ')
  case "$html_sz" in ''|*[!0-9]*) html_sz=0 ;; esac
  # Page >= 18 KB already survived past the ~16 KB TCP cutoff window on landing HTML
  if [ "$html_sz" -eq 0 ] || [ "$html_sz" -ge 18432 ]; then
    rm -f "$spa_html" "$spa_asset"
    return 0
  fi
  if ! grep -Eiq '(<html|<head|<script|<link|<!doctype)' "$spa_html" 2>/dev/null; then
    rm -f "$spa_html" "$spa_asset"
    return 0
  fi

  eff_url=$(printf '%s\n' "$out" | sed -n 's/^EFFECTIVE_URL://p')
  asset_line=$(LC_ALL=C awk -v dom="$domain" -v eff="$eff_url" -v sq="'" '
    BEGIN {
      dom = tolower(dom)
      bare = dom; sub(/^www\./, "", bare)
      base_dir = "/"
      if (eff != "") {
        u = eff; sub(/^https?:\/\/[^\/]*/, "", u)
        sub(/[?#].*$/, "", u)
        if (u != "" && match(u, /^.*\//)) base_dir = substr(u, RSTART, RLENGTH)
      }
      if (substr(base_dir, 1, 1) != "/") base_dir = "/" base_dir
    }
    function norm_ref(ref,   h, h_bare, path, tmp) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", ref)
      if (ref == "" || tolower(ref) ~ /^(data|javascript|mailto|blob|about):/ || tolower(ref) ~ /^http:\/\//) return ""
      if (tolower(ref) ~ /^https:\/\//) {
        tmp = substr(ref, 9)
        h = tmp; sub(/\/.*$/, "", h); sub(/:[0-9]+$/, "", h); h = tolower(h)
        h_bare = h; sub(/^www\./, "", h_bare)
        if (h != dom && h_bare != bare) return ""
        if (index(tmp, "/") > 0) path = substr(tmp, index(tmp, "/"))
        else path = "/"
      } else if (substr(ref, 1, 2) == "//") {
        tmp = substr(ref, 3)
        h = tmp; sub(/\/.*$/, "", h); sub(/:[0-9]+$/, "", h); h = tolower(h)
        h_bare = h; sub(/^www\./, "", h_bare)
        if (h != dom && h_bare != bare) return ""
        if (index(tmp, "/") > 0) path = substr(tmp, index(tmp, "/"))
        else path = "/"
      } else if (substr(ref, 1, 1) == "/") {
        path = ref
      } else {
        path = base_dir ref
      }
      if (path == "" || path == "/" || index(path, " ") > 0 || index(path, "\t") > 0 || index(path, sq) > 0 || index(path, "\"") > 0 || index(path, "<") > 0 || index(path, ">") > 0) return ""
      return path
    }
    function attr_val(chunk, name,   s, rest) {
      s = tolower(chunk)
      if (match(s, "(^|[[:space:]])" name "[[:space:]]*=[[:space:]]*\"[^\"]*\"")) {
        rest = substr(chunk, RSTART, RLENGTH)
        sub(/^[^"]*"/, "", rest); sub(/".*$/, "", rest)
        return rest
      }
      if (match(s, "(^|[[:space:]])" name "[[:space:]]*=[[:space:]]*" sq "[^" sq "]*" sq)) {
        rest = substr(chunk, RSTART, RLENGTH)
        sub("^[^" sq "]*" sq, "", rest); sub(sq ".*$", "", rest)
        return rest
      }
      return ""
    }
    {
      buf = buf " " $0
      if (length(buf) > 32768) buf = substr(buf, 1, 32768)
    }
    END {
      rest = buf
      while (match(tolower(rest), /<(script|link)[[:space:]][^>]*>/)) {
        tag_full = substr(rest, RSTART, RLENGTH)
        tag_low = tolower(tag_full)
        rest = substr(rest, RSTART + RLENGTH)
        if (substr(tag_low, 1, 7) == "<script") {
          p = norm_ref(attr_val(tag_full, "src"))
          if (p != "" && first_script == "") {
            first_script = "script\t" p
            break
          }
        } else {
          rel = tolower(attr_val(tag_full, "rel"))
          if ((rel ~ /(^|[[:space:]])stylesheet([[:space:]]|$)/ || rel ~ /(^|[[:space:]])modulepreload([[:space:]]|$)/) && first_style == "") {
            p = norm_ref(attr_val(tag_full, "href"))
            if (p != "") {
              first_style = (rel ~ /modulepreload/ ? "script" : "style") "\t" p
            }
          }
        }
      }
      if (first_script != "") print first_script
      else if (first_style != "") print first_style
    }
  ' "$spa_html" 2>/dev/null)

  rm -f "$spa_html"
  [ -n "$asset_line" ] || { rm -f "$spa_asset"; return 0; }

  kind_tag="${asset_line%%	*}"
  asset_path="${asset_line#*	}"
  [ -n "$asset_path" ] || { rm -f "$spa_asset"; return 0; }

  if [ "$kind_tag" = "style" ]; then
    sec_dest="style"
    accept_hdr="text/css,*/*;q=0.1"
  fi

  out=$(_probe_tls_curl "$bin" -sS -k -r 0-36863 -m 5 --connect-timeout 3 -o "$spa_asset" -A "$chrome_ua" \
    -H "Referer: https://${domain}/" \
    -H "Accept: $accept_hdr" \
    -H 'Sec-Fetch-Site: same-origin' -H 'Sec-Fetch-Mode: no-cors' -H "Sec-Fetch-Dest: $sec_dest" \
    -w "\nHTTP_CODE:%{http_code}\n" "https://${domain}${asset_path}" 2>&1); rc=$?

  if [ -f "$spa_asset" ]; then
    asset_sz=$(wc -c < "$spa_asset" 2>/dev/null | tr -d ' ')
    case "$asset_sz" in ''|*[!0-9]*) asset_sz=0 ;; esac
  fi
  rm -f "$spa_asset"
  acode=$(printf '%s\n' "$out" | sed -n 's/^HTTP_CODE://p')

  case "$rc" in
    18|28|52|56|124|143)
      if [ "$asset_sz" -gt 0 ]; then
        if [ "$asset_sz" -ge 12288 ] && [ "$asset_sz" -le 18432 ]; then
          printf 'ASSET\tfreeze\t%s\t%s\n' "$asset_path" "$asset_sz"
        elif [ "$asset_sz" -gt 18432 ] && [ "$asset_sz" -le 36864 ]; then
          printf 'ASSET\tlate_freeze\t%s\t%s\n' "$asset_path" "$asset_sz"
        else
          printf 'ASSET\tcutoff\t%s\t%s\n' "$asset_path" "$asset_sz"
        fi
      fi
      ;;
    0)
      case "$acode" in
        200|206) printf 'ASSET\tok\t%s\t%s\n' "$asset_path" "$asset_sz" ;;
      esac
      ;;
  esac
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
    case "$ip" in
      198.18.*|198.19.*)
        printf 'FAKE_IP\t%s\n' "$ip"
        if [ "$kind" = "curl" ]; then
          local doh_ip=""
          doh_ip=$(resolve_real_ipv4 "$d" "$bin" 2>/dev/null) || doh_ip=""
          if [ -n "$doh_ip" ] && [ "$doh_ip" != "$ip" ]; then
            printf 'REAL_IP\t%s\n' "$doh_ip"
          fi
        fi
        ;;
    esac
    ip_in_ipsets "$ip" "$LISTS_DIR"/ipset*.list | while IFS='	' read -r f entry; do
      role=$(printf '%s\n' "$used" | awk -v f="$f" -v x="$LISTS_DIR/ipset_exclude.list" '$2 == f { r = (f == x && $1 == "ipset") ? "ipset-exclude" : (r == "ipset-exclude" ? r : $1) } END {
        if (r == "ipset") print "ipset"; else if (r == "ipset-exclude") print "ipset-exclude"; else print "idle" }')
      printf 'LIST\t%s\t%s\t%s\n' "${f##*/}" "$role" "$entry"
    done
  fi

  [ "$kind" = none ] && { echo done; return 0; }
  [ "$kind" = "curl" ] && detect_pq_curve "$bin"
  local dc_tmp="$STATE_DIR/dc_probe.$$"
  rm -f "$dc_tmp".* "$STATE_DIR/spa_html.$$" "$STATE_DIR/spa_asset.$$" 2>/dev/null
  setup_probe_app_rule
  trap '_probe_reap_workers; rm -f "$dc_tmp".* "$STATE_DIR/spa_html.$$" "$STATE_DIR/spa_asset.$$" 2>/dev/null; cleanup_probe_app_rule' EXIT
  trap 'trap - EXIT; _probe_reap_workers; rm -f "$dc_tmp".* "$STATE_DIR/spa_html.$$" "$STATE_DIR/spa_asset.$$" 2>/dev/null; cleanup_probe_app_rule; exit 143' INT TERM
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
  local any_ok=0
  local has_dns_fail=0
  local has_freeze=0
  local rline
  for k in 1 2 3; do
    rline=$(cat "$dc_tmp.$k" 2>/dev/null)
    [ -n "$rline" ] && seen_res=1
    case "$rline" in
      ok\ *) any_ok=1; all_drop=0 ;;
      fail\ dns_fail) has_dns_fail=1; all_drop=0 ;;
      fail\ freeze|fail\ late_freeze) has_freeze=1; all_drop=0 ;;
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
  elif [ -z "$ip" ] && [ "$has_dns_fail" = "1" ] && [ "$kind" = "curl" ]; then
    local dns_ip=""
    dns_ip=$(resolve_real_ipv4 "$d" "$bin" 2>/dev/null) || dns_ip=""
    if [ -n "$dns_ip" ]; then
      printf 'DNS_POISON\t%s\n' "$dns_ip"
      printf 'REAL_IP\t%s\n' "$dns_ip"
    fi
  fi
  if [ "$any_ok" = "1" ] && [ "$has_freeze" = "0" ] && [ "$kind" = "curl" ] && [ "$d" != "gateway.discord.gg" ]; then
    _probe_same_origin_asset "$d" "$bin"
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
  probe_claim || return 1
  setup_probe_app_rule
  _stab_cleanup() {
    cleanup_probe_app_rule
    probe_release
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

    if [ "$code" != "000" ] && [ "$code" != "451" ] && { [ "$rc" = "0" ] || [ "$rc" = "22" ]; }; then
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
  if [ "$mode" = bench ]; then
    cmd_bench_strategies "$target_domain" "${3:-}" || return 1
    echo done
    return 0
  fi
  local tool
  local kind
  local bin
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  printf 'tool\t%s\n' "$kind"
  if [ "$kind" = none ]; then
    # The Java DoT transport and nslookup work without HTTP tools.
    case "$mode" in
      dns|all) mode=dns ;;
      *) echo done; return 0 ;;
    esac
  fi
  mkdir -p "$STATE_DIR"
  probe_claim || return 1
  trap '_probe_reap_workers; rm -f "$STATE_DIR/probe.hosts.$$"; rm -rf "$STATE_DIR/dns.$$"; cleanup_probe_app_rule; probe_release' EXIT
  trap 'exit 130' INT TERM
  setup_probe_app_rule

  # Preserve probe failures across cleanup so the UI can mark partial output.
  local probe_rc=0
  ( case "$mode" in
    net) cmd_net_info ;;
    web) cmd_probe_all_inner "$kind" "$bin" "$target_domain" ;;
    ru) cmd_probe_all_inner "$kind" "$bin" "$target_domain" "$LISTS_DIR/probe_ru.list" ;;
    tcp16) cmd_probe_tcp16 ;;
    whitelist) cmd_probe_whitelist ;;
    dns) cmd_probe_dns ;;
    tg) cmd_probe_tg ;;
    all|*)
      # `whitelist` stays out of `all`: it is a search that runs until it finds a
      # name or exhausts the pool, not a fixed sweep, and on a clean network it
      # has nothing to do but still pays for the baseline.
      cmd_net_info
      cmd_probe_all_inner "$kind" "$bin" "$target_domain" || probe_rc=1
      cmd_probe_tcp16 || probe_rc=1
      cmd_probe_dns || probe_rc=1
      cmd_probe_tg || probe_rc=1
      exit "$probe_rc"
      ;;
  esac ) || probe_rc=$?

  cleanup_probe_app_rule
  probe_release
  trap - EXIT INT TERM
  echo done
  return "$probe_rc"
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

_gv_pool_scan() { # <curl_bin> <cdn_host> [gv_ip]
  local bin="$1"
  local cdn="$2"
  local known_ip="${3:-}"
  local pool=""
  case "$cdn" in
    rr*---sn-*.googlevideo.com)
      pool="${cdn#*---}"
      pool="${pool%.googlevideo.com}"
      ;;
    *) return 0 ;;
  esac
  [ -n "$pool" ] || return 0
  local to=""
  if command -v timeout >/dev/null 2>&1; then to="timeout 4"; fi
  local tmp_pool="${STATE_DIR:-/tmp}/gv_pool.$$.tmp"
  rm -f "$tmp_pool" 2>/dev/null
  local n=1
  while [ "$n" -le 4 ]; do
    (
      local h="rr${n}---${pool}.googlevideo.com"
      local ip=""
      local resp=""
      local tls_ok=0
      local http_ok=0
      local code=""
      local rargs=""
      resp=$($to "$bin" -s -m 3 --connect-timeout 2 "https://dns.google/resolve?name=${h}&type=A" 2>/dev/null)
      if [ -n "$resp" ]; then
        ip=$(printf '%s\n' "$resp" | extract_doh_ipv4 2>/dev/null || :)
      fi
      if [ -z "$ip" ] && [ "$h" = "$cdn" ] && [ -n "$known_ip" ]; then
        ip="$known_ip"
      fi
      if [ -n "$ip" ]; then
        rargs="--resolve ${h}:443:${ip}"
      fi
      code=$($to "$bin" -s -k -I $rargs -o /dev/null -m 3 --connect-timeout 2 -w '%{http_code}' "https://${h}/generate_204" 2>/dev/null | tr -cd '0-9')
      case "$code" in
        200|204|301|302|400|403|404) tls_ok=1 ;;
      esac
      if [ -n "$ip" ]; then
        rargs="--resolve ${h}:80:${ip}"
      else
        rargs=""
      fi
      code=$($to "$bin" -s -I $rargs -o /dev/null -m 3 --connect-timeout 2 -w '%{http_code}' "http://${h}/generate_204" 2>/dev/null | tr -cd '0-9')
      case "$code" in
        200|204|301|302|400|403|404) http_ok=1 ;;
      esac
      printf '%s\t%s\t%s\t%s\t%s\n' "$n" "$h" "${ip:-—}" "$tls_ok" "$http_ok" >> "$tmp_pool"
    ) &
    n=$((n + 1))
  done
  wait
  if [ -s "$tmp_pool" ]; then
    sort -n "$tmp_pool" | while IFS="$(printf '\t')" read -r idx ph pip ptls phttp; do
      printf 'GOOGLEVIDEO_POOL\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$ph" "$pip" "$ptls" "$phttp"
    done
    local sum_line
    sum_line=$(awk -F'\t' '{ tot++; if ($4 == 1) tok++; if ($5 == 1) hok++ } END { printf "%d/%d\t%d/%d", tok + 0, tot + 0, hok + 0, tot + 0 }' "$tmp_pool")
    printf 'GOOGLEVIDEO_POOL_SUM\t%s\n' "$sum_line"
  fi
  rm -f "$tmp_pool" 2>/dev/null
  return 0
}

_gv_media_probe() { # <curl_bin> [cdn_host] [gv_ip]
  local bin="$1"
  local cdn="${2:-}"
  local gv_ip="${3:-}"
  local to=""
  if command -v timeout >/dev/null 2>&1; then to="timeout 5"; fi
  local tmp_w="${STATE_DIR:-/tmp}/gv_watch.$$.tmp"
  local tmp_u="${STATE_DIR:-/tmp}/gv_urls.$$.tmp"
  local watch_url="${NFQWS_GV_WATCH_URL:-https://www.youtube.com/watch?v=aqz-KE-bpKQ}"
  local fb_url="${NFQWS_GV_REPORT_URL:-https://redirector.googlevideo.com/report_error}"
  local media_url=""
  local has_sabr=0
  local has_h3=0
  local rng=""
  local code=""
  local sz=""
  rm -f "$tmp_w" "$tmp_u" 2>/dev/null
  if $to "$bin" -s -k -m 4 --connect-timeout 3 -A 'Mozilla/5.0' -o "$tmp_w" "$watch_url" >/dev/null 2>&1; then
    if grep -Eq '("serverAbrStreamingUrl"|[?&]sabr=1)' "$tmp_w" 2>/dev/null; then
      has_sabr=1
    fi
    grep -Eo 'https:(\\/|/)[^"'\''<> ]*googlevideo\.com(\\/|/)videoplayback[^"'\''<> ]*' "$tmp_w" > "$tmp_u" 2>/dev/null || true
    media_url=$(grep -v 'sabr=1' "$tmp_u" 2>/dev/null | head -n1 | sed 's/\\u0026/\&/g; s#\\/#/#g')
    if [ -z "$media_url" ]; then
      media_url=$(head -n1 "$tmp_u" 2>/dev/null | sed 's/\\u0026/\&/g; s#\\/#/#g')
    fi
  fi
  rm -f "$tmp_w" "$tmp_u" 2>/dev/null

  # Classic non-SABR Range GET check
  if [ -n "$media_url" ]; then
    case "$media_url" in
      *sabr=1*) ;;
      *)
        rng=$($to "$bin" -s -k -r 0-1023 -o /dev/null -m 4 --connect-timeout 3 -w '%{http_code}\t%{size_download}' "$media_url" 2>/dev/null)
        code=$(printf '%s' "$rng" | cut -f1 | tr -cd '0-9')
        sz=$(printf '%s' "$rng" | cut -f2 | tr -cd '0-9')
        case "$code" in
          200|206)
            if [ "${sz:-0}" -gt 0 ] 2>/dev/null; then
              printf 'GOOGLEVIDEO_VIDEO\tok\n'
              return 0
            fi
            ;;
        esac
        ;;
    esac
  fi

  # SABR / QUIC-primary delivery check: probe HTTP/3 directly against the discovered GGC node
  _probe_curl_caps "$bin"
  has_h3="$PROBE_H3"
  if [ "$has_h3" = "1" ] && [ -n "$cdn" ] && [ "$cdn" != "—" ]; then
    code=$($to "$bin" -s -k --http3-only -o /dev/null -m 4 --connect-timeout 3 -w '%{http_code}' "https://${cdn}/generate_204" 2>/dev/null | tr -cd '0-9')
    case "$code" in
      200|204|301|302|400|403|404)
        if [ "$has_sabr" = "1" ]; then
          printf 'GOOGLEVIDEO_VIDEO\tsabr_quic\n'
        else
          printf 'GOOGLEVIDEO_VIDEO\tok_h3\n'
        fi
        return 0
        ;;
    esac
  fi

  # Distinguish GGC TLS-CH blackhole (HTTP/80 or neutral-SNI TLS ok, video-SNI TLS blocked)
  if [ -n "$cdn" ] && [ "$cdn" != "—" ]; then
    local tls_code=""
    local http_code=""
    tls_code=$($to "$bin" -s -k -I -o /dev/null -m 3 --connect-timeout 2 -w '%{http_code}' "https://${cdn}/generate_204" 2>/dev/null | tr -cd '0-9')
    case "$tls_code" in
      ''|000)
        http_code=$($to "$bin" -s -I -o /dev/null -m 3 --connect-timeout 2 -w '%{http_code}' "http://${cdn}/generate_204" 2>/dev/null | tr -cd '0-9')
        case "$http_code" in
          200|204|301|302|400|403|404)
            printf 'GOOGLEVIDEO_VIDEO\tsni_blackhole\n'
            return 0
            ;;
        esac
        if [ -n "$gv_ip" ]; then
          local white_code=""
          white_code=$($to "$bin" -s -k -I -o /dev/null --resolve "ya.ru:443:${gv_ip}" -m 3 --connect-timeout 2 -w '%{http_code}' "https://ya.ru/" 2>/dev/null | tr -cd '0-9')
          case "$white_code" in
            200|204|301|302|400|403|404)
              printf 'GOOGLEVIDEO_VIDEO\tsni_blackhole\n'
              return 0
              ;;
          esac
        fi
        ;;
    esac
  fi

  code=$($to "$bin" -s -k -o /dev/null -m 3 --connect-timeout 2 -w '%{http_code}' "$fb_url" 2>/dev/null | tr -cd '0-9')
  case "$code" in
    ''|000) printf 'GOOGLEVIDEO_VIDEO\tfail\n' ;;
    *)
      if [ "$has_sabr" = "1" ] && [ "$has_h3" = "0" ]; then
        printf 'GOOGLEVIDEO_VIDEO\tsabr_no_h3\n'
      else
        printf 'GOOGLEVIDEO_VIDEO\tdegraded\n'
      fi
      ;;
  esac
  return 0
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
  if [ "$kind" = "curl" ] && { [ -z "${MOCK_IPT_STORE:-}" ] || [ -n "${NFQWS_GV_MEDIA_TEST:-}" ]; }; then
    _gv_media_probe "$bin" "$cdn" "$gv_ip"
    if [ -z "${MOCK_IPT_STORE:-}" ] || [ -n "${NFQWS_GV_POOL_TEST:-}" ]; then
      _gv_pool_scan "$bin" "$cdn" "$gv_ip"
    fi
  fi
}

cmd_tg_affinity() {
  if [ ! -s "$TG_AFFINITY_FILE" ]; then
    cmd_probe_tg >/dev/null 2>&1
  fi
  if [ -s "$TG_AFFINITY_FILE" ]; then cat "$TG_AFFINITY_FILE"; else echo '{}'; fi
}
