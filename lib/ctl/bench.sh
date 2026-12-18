#!/system/bin/sh
# lib/ctl/bench.sh — bench
# Parallel and serial strategy benchmark engine.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# ---------------------------------------------------------------- strategy benchmark
# Parallel benchmark spawns private nfqws2 instances on isolated queues, measuring
# multiple strategies concurrently without restarting service or dropping user connections.
# <128 MB RAM: avoid spawning extra instances to prevent OOM
# Budget 256 MB RAM for system

BENCH_PORT_WIDTH=256   # TIME_WAIT retains port ~1min while slot opens tens of connections per round
BENCH_PORT_BASE=0
BENCH_ACTIVE=""
BENCH_WORKERS=""
BENCH_STATS=""
BENCH_ROUND=""
BENCH_TOTAL=0
BENCH_VERIFIED=""
BENCH_VERIFY_MAX=3
BENCH_PARALLEL_TRIED=0
BENCH_FAST=0
BENCH_VERIFY_PHASE=0
BENCH_FORCE_IPV4=0
BENCH_SCREEN_FILE=""

bench_slot_q() { printf '%s' "$((NFQUEUE_NUM + 1 + $1))"; }
bench_slot_lo() { printf '%s' "$((BENCH_PORT_BASE + $1 * BENCH_PORT_WIDTH))"; }

bench_slot_count() { # [free KB] -> slot count; BENCH_SLOTS sets explicitly, 0 = sequential
  local n
  local avail="${1:-}"
  case "${BENCH_SLOTS:-}" in
    ''|*[!0-9]*) ;;
    *)
      n="$BENCH_SLOTS"
      [ "$n" -gt "$BENCH_SLOTS_MAX" ] && n="$BENCH_SLOTS_MAX"
      printf '%s' "$n"
      return 0 ;;
  esac
  [ -n "$avail" ] || avail=$(awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null)
  case "$avail" in ''|*[!0-9]*) avail=0 ;; esac
  if [ "$avail" -lt 131072 ]; then printf '0'; return 0; fi
  n=$(( (avail - 262144) / 65536 ))
  [ "$n" -gt "$BENCH_SLOTS_MAX" ] && n="$BENCH_SLOTS_MAX"
  [ "$n" -lt 1 ] && n=1
  printf '%s' "$n"
}

bench_ports_free() { # <lo> <hi> -> 0 if no sockets exist in range
  local f
  local n
  for f in "${PROC_NET_ROOT:-/proc/net}"/tcp "${PROC_NET_ROOT:-/proc/net}"/tcp6 \
           "${PROC_NET_ROOT:-/proc/net}"/udp "${PROC_NET_ROOT:-/proc/net}"/udp6; do
    [ -r "$f" ] || continue
    # Hex port conversion without gawk strtonum
    n=$(awk -v lo="$1" -v hi="$2" '
      function hex(h,   i, c, v, r) {
        r = 0; h = toupper(h)
        for (i = 1; i <= length(h); i++) {
          c = substr(h, i, 1); v = index("0123456789ABCDEF", c) - 1
          if (v < 0) return -1
          r = r * 16 + v
        }
        return r
      }
      NR > 1 { p = hex(substr($2, index($2, ":") + 1)); if (p >= lo && p <= hi) c++ }
      END { print c + 0 }' "$f" 2>/dev/null)
    [ "${n:-0}" -gt 0 ] && return 1
  done
  return 0
}

bench_port_base() { # <slots> -> first port of slot range
  local need=$(( $1 * BENCH_PORT_WIDTH )) rng lo hi cand r
  r="${PROC_SYS_ROOT:-/proc/sys}/net/ipv4/ip_local_port_range"
# Wait for nfqws2 queue binding before injecting firewall rules
  rng=$(awk 'NR == 1 { print $1 " " $2; exit }' "$r" 2>/dev/null)
  lo="${rng% *}"; hi="${rng#* }"
  case "$lo" in ''|*[!0-9]*) lo=32768 ;; esac
  case "$hi" in ''|*[!0-9]*) hi=60999 ;; esac
  for cand in $((hi + 1)) $((lo - need)); do
    [ "$cand" -lt 10240 ] && continue
    [ "$((cand + need - 1))" -gt 65535 ] && continue
    if bench_ports_free "$cand" "$((cand + need - 1))"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

bench_curl_local_port() { # <curl> -> 0 if --local-port supported
# Substitute entire strategy mode with $MODE_ALL preserving quotes
  "$1" --local-port 1024-65535 --version >/dev/null 2>&1 || return 1
  return 0
}

bench_parallel_possible() { # <mode> <curl> -> "<slots> <first port>", else code 1
  local n
  local base
  [ "$1" = "curl" ] || return 1
  case "$NFQUEUE_NUM" in ''|*[!0-9]*) return 1 ;; esac
  n=$(bench_slot_count)
  [ "$n" -gt 0 ] || return 1
  [ "$((NFQUEUE_NUM + n))" -le 65535 ] || return 1
  bench_curl_local_port "$2" || return 1
  base=$(bench_port_base "$n") || return 1
  printf '%s %s' "$n" "$base"
}

bench_jumps() { # <cmd> — jumps first: service may have re-applied rules
  local C="$1"
  local hook
  local chain
  for hook in "POSTROUTING $BENCH_CHAIN_OUT" "PREROUTING $BENCH_CHAIN_IN"; do
    chain="${hook#* }"
    hook="${hook%% *}"
    while $C -w -t mangle -D "$hook" -j "$chain" 2>/dev/null; do :; done
    $C -w -t mangle -I "$hook" 1 -j "$chain" 2>/dev/null || return 1
  done
  return 0
}

_bench_prep_out_chain() { # <cmd>
  $1 -w -t mangle -A $BENCH_CHAIN_OUT -m mark --mark $MARK_PROCESSED -j RETURN 2>/dev/null || return 1
  return 0
}

bench_chains_up() {
  local C
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    $C -w -t mangle -N $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -N $BENCH_CHAIN_IN 2>/dev/null
    if ! $C -w -t mangle -F $BENCH_CHAIN_OUT 2>/dev/null ||
       ! $C -w -t mangle -F $BENCH_CHAIN_IN 2>/dev/null ||
       ! _bench_prep_out_chain "$C" ||
       ! bench_jumps "$C"; then
      bench_chains_down 2>/dev/null
      return 1
    fi
  done
  return 0
}

_bench_slot_rules_del() { # <i>
  local i="$1"
  local q
  local lo
  local hi
  local C
  q=$(bench_slot_q "$i"); lo=$(bench_slot_lo "$i"); hi=$((lo + BENCH_PORT_WIDTH - 1))
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    while $C -w -t mangle -D $BENCH_CHAIN_OUT -p tcp --sport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null; do :; done
    while $C -w -t mangle -D $BENCH_CHAIN_OUT -p udp --sport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null; do :; done
    while $C -w -t mangle -D $BENCH_CHAIN_IN -p tcp --dport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null; do :; done
    while $C -w -t mangle -D $BENCH_CHAIN_IN -p udp --dport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null; do :; done
  done
}

bench_slot_rules() { # <i> — slot rules, applied only after instance is running
  local i="$1"
  local q
  local lo
  local hi
  local C
  q=$(bench_slot_q "$i"); lo=$(bench_slot_lo "$i"); hi=$((lo + BENCH_PORT_WIDTH - 1))
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    if ! $C -w -t mangle -A $BENCH_CHAIN_OUT -p tcp --sport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null ||
       ! $C -w -t mangle -A $BENCH_CHAIN_OUT -p udp --sport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null ||
       ! $C -w -t mangle -A $BENCH_CHAIN_IN -p tcp --dport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null ||
       ! $C -w -t mangle -A $BENCH_CHAIN_IN -p udp --dport "$lo:$hi" -j NFQUEUE --queue-num "$q" --queue-bypass 2>/dev/null; then
      _bench_slot_rules_del "$i"
      return 1
    fi
  done
  return 0
}

bench_round_reset() {
  local C rbin
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    rbin="${C}-restore"
    if command -v "$rbin" >/dev/null 2>&1; then
      if "$rbin" --noflush <<EOF 2>/dev/null; then
*mangle
:$BENCH_CHAIN_OUT - [0:0]
:$BENCH_CHAIN_IN - [0:0]
-A $BENCH_CHAIN_OUT -m mark --mark $MARK_PROCESSED -j RETURN
COMMIT
EOF
        continue
      fi
    fi
    $C -w -t mangle -F $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -F $BENCH_CHAIN_IN 2>/dev/null
    _bench_prep_out_chain "$C"
  done
  : > "$BENCH_ROUND"
  BENCH_ACTIVE=""
  BENCH_WORKERS=""
  return 0
}

bench_slot_args() { # <slot_conf> <queue> <log> -> private instance arguments
  (
    . "$1" >/dev/null 2>&1 || exit 1
    set_defaults
    NFQUEUE_NUM="$2"
    NFQWS_LOG="$3"
    LOG_LEVEL=0
    NFQWS_ARGS_UDP=""
    NFQWS_ARGS_QUIC=""
    NFQWS_NO_STAT=1
    export NFQWS_NO_STAT
    validate_args_conf >/dev/null 2>&1 || exit 1
    _startup_args
  )
}

bench_slot_alive() { # <i>
  local pidf="$STATE_DIR/bench_slot.$1.pid"
  local pid
  [ -f "$pidf" ] || return 1
  pid=$(cat "$pidf" 2>/dev/null)
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  pid_is_ours "$pid"
}

# Private orchestrator state for bench instances
bench_slot_bound() { # <i>
  local f="${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue"
  local q
  [ -r "$f" ] || return 0
  q=$(bench_slot_q "$1")
  awk -v q="$q" '$1 == q { found = 1 } END { exit !found }' "$f" 2>/dev/null
}

bench_slot_seq() { # <i> -> slot i queue packet counter (id_sequence)
  local f="${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue"
  local q
  [ -r "$f" ] || return 0
  q=$(bench_slot_q "$1")
  awk -v q="$q" '$1 == q { print $8; exit }' "$f" 2>/dev/null
}

bench_queue_seq() { # [queue_num] -> queue packet counter
  local f="${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue"
  local q="${1:-$NFQUEUE_NUM}"
  [ -r "$f" ] || return 0
  awk -v q="$q" '$1 == q { print $8; exit }' "$f" 2>/dev/null
}

  # Separate log file per probe to avoid write races
bench_set_mode_all() { # <source> <dest>
  local tmp="$2.tmp.$$"
  awk '
    function qcount(s,   t) { t = s; return gsub(/"/, "", t) }
    /^NFQWS_EXTRA_ARGS=/ {
      print "NFQWS_EXTRA_ARGS=\"$MODE_ALL\""
      skip = qcount($0) % 2
      next
    }
    skip { if (qcount($0) % 2) skip = 0; next }
    { print }' "$1" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$2"
}

bench_slot_start() { # <i> <strategy>
  local i="$1"
  local st="$2"
  local q
  local conf
  local log
  local pidf
  local args
  local dpid
  local w=0
  q=$(bench_slot_q "$i")
  conf="$STATE_DIR/bench_slot.$i.conf"
  log="$STATE_DIR/bench_slot.$i.log"
  pidf="$STATE_DIR/bench_slot.$i.pid"
  bench_slot_stop "$i"
  build_strategy_conf "$st" "$conf.raw" || { rm -f "$conf.raw"; return 1; }
  bench_set_mode_all "$conf.raw" "$conf" || { rm -f "$conf.raw"; return 1; }
  rm -f "$conf.raw"
  validate_strategy_blob_references "$conf" >/dev/null 2>&1 || return 1
  args=$(bench_slot_args "$conf" "$q" "$log") || return 1
  [ -n "$args" ] || return 1
  rm -f "$pidf"
  (
    cd "$MODDIR/bin" || exit 1
    set -f
    "$NFQWS_BIN" --daemon --pidfile="$pidf" $args >> "$log" 2>&1
  ) || return 1
  while [ "$w" -lt 10 ]; do
    [ -f "$pidf" ] && break
    sleep 0.2 2>/dev/null || sleep 1
    w=$((w + 1))
  done
  bench_slot_alive "$i" || return 1
  dpid=$(cat "$pidf" 2>/dev/null)
  [ -n "$dpid" ] && unfreeze_process "$dpid"
  w=0
  while [ "$w" -lt 10 ]; do
    bench_slot_bound "$i" && return 0
    bench_slot_alive "$i" || return 1
    sleep 0.2 2>/dev/null || sleep 1
    w=$((w + 1))
  done
  return 1
}

bench_screen_pick() { # <baseline_res> <hosts_file> -> writes up to 2 canary hosts
  local res="$1"
  local hosts="$2"
  local out="${BENCH_SCREEN_FILE:-}"
  local c1=""
  local c2=""
  local h
  [ -n "$out" ] || return 0
  [ -s "$res" ] || return 0
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    case "$h" in \#*) continue ;; esac
    if ! awk -F'\t' -v h="$h" '$1 == h && $3 ~ /^ok( |$)/ { f=1; exit } END { exit !f }' "$res" 2>/dev/null; then
      if [ -z "$c1" ]; then c1="$h"
      elif [ -z "$c2" ]; then c2="$h"; break
      fi
    fi
  done < "$hosts"
  if [ -n "$c1" ]; then
    [ -n "$c2" ] || c2="gateway.discord.gg"
    printf '%s\n%s\n' "$c1" "$c2" > "$out.tmp.$$" && mv -f "$out.tmp.$$" "$out" 2>/dev/null || rm -f "$out.tmp.$$"
  fi
}

bench_screen() { # <mode> <curl> <res> <tag> -> 0 if strategy passes filter
  local kind="$1"
  local bin="$2"
  local res="$3"
  local f="$STATE_DIR/bench_screen.$4.$$.tmp"
  local h1="www.youtube.com"
  local h2="gateway.discord.gg"
  local r_yt
  local r_dc
  if [ -n "${BENCH_SCREEN_FILE:-}" ] && [ -s "$BENCH_SCREEN_FILE" ]; then
    h1=$(sed -n '1p' "$BENCH_SCREEN_FILE" 2>/dev/null)
    h2=$(sed -n '2p' "$BENCH_SCREEN_FILE" 2>/dev/null)
    [ -n "$h1" ] || h1="www.youtube.com"
    [ -n "$h2" ] || h2="gateway.discord.gg"
  fi
# Candidate leaders: highest ok count, then lowest latency
  if [ "$BENCH_FAST" = "1" ]; then
    ( PROBE_MAX_TIME=4 PROBE_CONN_TIMEOUT=3 PROBE_MAX_REDIRS=1 PROBE_SH_TIMEOUT=5 probe_attempt "$kind" "$bin" "$h1" 3 > "$f.yt" ) &
    ( PROBE_MAX_TIME=4 PROBE_CONN_TIMEOUT=3 PROBE_MAX_REDIRS=1 PROBE_SH_TIMEOUT=5 probe_attempt "$kind" "$bin" "$h2" 3 > "$f.dc" ) &
  else
    ( probe_attempt "$kind" "$bin" "$h1" 3 > "$f.yt" ) &
    ( probe_attempt "$kind" "$bin" "$h2" 3 > "$f.dc" ) &
  fi
  wait
  r_yt=$(cat "$f.yt" 2>/dev/null)
  r_dc=$(cat "$f.dc" 2>/dev/null)
  rm -f "$f.yt" "$f.dc"
  if [ "${r_yt%% *}" != "ok" ] && [ "${r_dc%% *}" != "ok" ]; then
    printf 'yt\t3\t%s\n' "$r_yt" >> "$res"
    printf 'dc\t3\t%s\n' "$r_dc" >> "$res"
    return 1
  fi
  return 0
}

bench_hosts_probe() { # <mode> <curl> <hostlist> <res>
  local kind="$1"
  local bin="$2"
  local hosts="$3"
  local res="$4"
  local h
  local batch=0
  local fast="${BENCH_FAST:-0}"
  while IFS= read -r h; do
    [ -z "$h" ] && continue
    case "$h" in \#*) continue ;; esac
    (
      if [ "$fast" = "1" ]; then
        local r
        r=$(PROBE_MAX_TIME=4 PROBE_CONN_TIMEOUT=3 PROBE_MAX_REDIRS=1 PROBE_SH_TIMEOUT=5 probe_attempt "$kind" "$bin" "$h" 3)
        printf '%s\t%s\t%s\n' "$h" 3 "$r" >> "$res"
      else
        local k=1
        local r
        while [ "$k" -le 3 ]; do
          r=$(probe_attempt "$kind" "$bin" "$h" "$k")
          printf '%s\t%s\t%s\n' "$h" "$k" "$r" >> "$res"
          k=$((k + 1))
        done
      fi
    ) &
    batch=$((batch + 1))
    if [ "$batch" -ge 5 ]; then
      wait
      batch=0
    fi
  done < "$hosts"
  wait
}

bench_failed() { # <idx> <strategy> <reason> [total]
  local idx="$1"
  local st="$2"
  local reason="$3"
  local total="${4:-0}"
  printf 'BENCH_RES\t%s\t%s\t0\t%s\t0\t%s\t0\t0\n' "$idx" "$st" "$total" "$reason"
  printf '%s\t%s\t0\t%s\t0\t%s\t0\t0\t99999\t99999\t0\n' "$idx" "$st" "$total" "$reason" >> "$BENCH_STATS"
}

bench_strategy_gw_ok() { # <strategy_name> -> 0 if Discord-gateway-friendly, 1 if unprimed large seqovl/offset
  local st="$1"
  local f="$STRATEGIES_DIR/$st.conf"
  [ -f "$f" ] || return 0
  awk '
    /^[[:space:]]*#/ { next }
    {
      if ($0 ~ /hostfakesplit/ || $0 ~ /--lua-desync=fake:[^" ]*tcp_ts/) primed = 1
      if ($0 ~ /--lua-desync=(multisplit|multidisorder|fakedsplit|fakeddisorder):[^" ]*seqovl=[0-9]{3,}/) big_ovl = 1
      if ($0 ~ /--lua-desync=[^" ]*pos=([^: "]*,)?([4-9][0-9]|[1-9][0-9][0-9])([,: "]|$)/) big_pos = 1
    }
    END {
      if (primed) exit 0
      if (big_ovl || big_pos) exit 1
      exit 0
    }' "$f" 2>/dev/null
}

bench_aggregate() { # <res> <idx> <strategy> — prints BENCH_RES and aggregates stats
  local res="$1"
  local idx="$2"
  local st="$3"
  local ok_cnt=0
  local total_cnt=0
  local avg_ms=0
  local top_fail="-"
  local yt_ok=0
  local dc_ok=0
  local yt_avg=99999
  local dc_avg=99999
  local broken_cnt=0
  local rank_ok=0
  local gw_bad=0
  local base_f="$STATE_DIR/bench_baseline_res.$$.tmp"
  local write_base=0
  local has_base=0
  [ "$idx" = "0" ] && [ "${BENCH_VERIFY_PHASE:-0}" != "1" ] && { : > "$base_f"; write_base=1; }
  [ "$idx" != "0" ] && [ -s "$base_f" ] && has_base=1
  if ! bench_strategy_gw_ok "$st"; then
    gw_bad=1
  fi
  if [ -s "$res" ] || [ "$has_base" = "1" ]; then
    local _res_in="$res"
    [ -f "$res" ] || _res_in=/dev/null
    local _agg_line
    _agg_line=$(awk -F'\t' -v has_base="$has_base" -v write_base="$write_base" -v base_f="$base_f" '
      BEGIN {
        ok_cnt = 0; tot = 0; sum_ms = 0; yt_ok = 0; yt_sum = 0; dc_ok = 0; dc_sum = 0; brk = 0; r_ok = 0
      }
      has_base == 1 && NR == FNR {
        sub(/\r$/, "")
        if ($0 != "") base[$0] = 1
        next
      }
      {
        r_val = $3
        if (r_val == "") next
        h_val = $1
        p_val = $2 + 0
        sp = index(r_val, " ")
        if (sp > 0) {
          r_st = substr(r_val, 1, sp - 1)
          r_det = substr(r_val, sp + 1)
        } else {
          r_st = r_val
          r_det = ""
        }
        tot++
        is_yt = (index(h_val, "youtube") > 0 || index(h_val, "googlevideo") > 0)
        is_dc = (index(h_val, "discord") > 0)
        if (r_st == "ok") {
          ok_cnt++
          if (p_val == 1 || index(h_val, "gateway.discord.gg") > 0) r_ok += 3
          else if (p_val == 3) r_ok += 2
          else r_ok += 1
          ms = r_det + 0
          sum_ms += ms
          if (is_yt) { yt_ok++; yt_sum += ms }
          if (is_dc) { dc_ok++; dc_sum += ms }
          res_ok[h_val] = 1
          if (write_base == 1 && !(h_val in seen_b)) {
            seen_b[h_val] = 1
            print h_val > base_f
          }
        } else if (r_det != "") {
          n = split(r_det, toks, /[ \t]+/)
          for (j = 1; j <= n; j++) {
            if (toks[j] != "") fcnt[toks[j]]++
          }
        }
      }
      END {
        if (write_base == 1) close(base_f)
        if (has_base == 1) {
          for (bh in base) if (!(bh in res_ok)) brk++
        }
        avg_ms = ok_cnt > 0 ? int(sum_ms / ok_cnt) : 0
        yt_avg = yt_ok > 0 ? int(yt_sum / yt_ok) : 99999
        dc_avg = dc_ok > 0 ? int(dc_sum / dc_ok) : 99999
        top = "-"; maxf = 0
        for (r in fcnt) {
          if (fcnt[r] > maxf || (fcnt[r] == maxf && r < top)) {
            maxf = fcnt[r]; top = r
          }
        }
        printf "%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\n", ok_cnt, tot, avg_ms, top, yt_ok, dc_ok, yt_avg, dc_avg, brk, r_ok
      }
    ' $([ "$has_base" = "1" ] && printf '%s ' "$base_f") "$_res_in")
    IFS="$(printf '\t')" read -r ok_cnt total_cnt avg_ms top_fail yt_ok dc_ok yt_avg dc_avg broken_cnt rank_ok <<EOF
$_agg_line
EOF
  fi
  printf 'BENCH_RES\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$idx" "$st" "$ok_cnt" "$total_cnt" "$avg_ms" "$top_fail" "$yt_ok" "$dc_ok"
  [ "$broken_cnt" -gt 0 ] && printf 'BENCH_REGRESSION\t%s\t%s\t%s\n' "$idx" "$st" "$broken_cnt"
  [ "$gw_bad" = "1" ] && [ "$dc_ok" -gt 0 ] && printf 'BENCH_GW_WARN\t%s\t%s\tgateway_unprimed\n' "$idx" "$st"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$idx" "$st" "$ok_cnt" "$total_cnt" "$avg_ms" "$top_fail" "$yt_ok" "$dc_ok" "$yt_avg" "$dc_avg" "$broken_cnt" "$rank_ok" "$gw_bad" >> "$BENCH_STATS"
}

# IPv6 disabled: probe only IPv4
bench_best_line() { # -> idx<TAB>name<TAB>ok<TAB>total<TAB>avg<TAB>yt<TAB>dc
  if [ ! -s "$BENCH_STATS" ]; then
    printf '%s\t%s\t0\t0\t0\t%s\t%s\n' - - - -
    return 0
  fi
  awk -F'\t' -v only="$BENCH_VERIFIED" '
    BEGIN { if (only != "") { m = split(only, keep, " "); for (j = 1; j <= m; j++) want[keep[j]] = 1 } }
    { if (only != "" && !($1 in want)) next
      i = $1
      if (!(i in seen)) { seen[i] = 1; order[++n] = i }
      name[i] = $2; ok[i] = $3 + 0; tot[i] = $4 + 0; avg[i] = $5 + 0
      yt[i] = $7 + 0; yta[i] = $9 + 0; dc[i] = $8 + 0; dca[i] = $10 + 0
      brk[i] = $11 + 0
      rank[i] = (NF >= 12 ? $12 + 0 : $3 + 0)
      gwb[i] = (NF >= 13 ? $13 + 0 : 0) }
    END {
      bo = -1; br = -999999; ba = 0; bt = 0; bi = "-"; bn = "-"; by = ""; bd = ""
      byo = 0; bya = 0; bdo = 0; bdgw = 9; bda = 0
      for (j = 1; j <= n; j++) {
        i = order[j]
        eff_ok = ok[i] - (brk[i] * 3)
        eff_rank = rank[i] - gwb[i]
        if (eff_ok > bo || (eff_ok == bo && eff_rank > br) || (eff_ok == bo && eff_rank == br && bo > 0 && avg[i] < ba)) {
          bo = eff_ok; br = eff_rank; bt = tot[i]; ba = avg[i]; bi = i; bn = name[i]
        }
        if (yt[i] > byo || (yt[i] == byo && byo > 0 && yta[i] < bya)) { byo = yt[i]; bya = yta[i]; by = name[i] }
        if (dc[i] > bdo || (dc[i] > 0 && dc[i] == bdo && gwb[i] < bdgw) || (dc[i] == bdo && gwb[i] == bdgw && bdo > 0 && dca[i] < bda)) {
          bdo = dc[i]; bdgw = gwb[i]; bda = dca[i]; bd = name[i]
        }
      }
      if (bo <= 0) { bi = "-"; bn = "-"; bo = 0; bt = 0; ba = 0 }
      if (by == "") by = "-"
      if (bd == "") bd = "-"
      printf "%s\t%s\t%d\t%d\t%d\t%s\t%s\n", bi, bn, bo, bt, ba, by, bd
    }' "$BENCH_STATS"
}

bench_best_read() { # populates caller b_idx b_name b_ok b_total b_avg b_yt b_dc
  IFS="$(printf '\t')" read -r b_idx b_name b_ok b_total b_avg b_yt b_dc <<EOF
$(bench_best_line)
EOF
}

# Verify firewall jump ordering after watchdog/network changes
bench_top_indices() { # <count> -> space-separated idx
  local k="${1:-3}"
  [ -s "$BENCH_STATS" ] || return 0
  awk -F'\t' -v k="$k" '
    { i = $1
      if (!(i in seen)) { seen[i] = 1; order[++n] = i }
      ok[i] = ($3 + 0) - (($11 + 0) * 3); avg[i] = $5 + 0 }
    END {
      for (t = 1; t <= k; t++) {
        bi = ""; bo = 0; ba = 0
        for (j = 1; j <= n; j++) {
          i = order[j]
          if ((i in taken) || ok[i] <= 0) continue
          if (bi == "" || ok[i] > bo || (ok[i] == bo && avg[i] < ba)) { bi = i; bo = ok[i]; ba = avg[i] }
        }
        if (bi == "") break
        taken[bi] = 1
        printf "%s ", bi
      }
      printf "\n"
    }' "$BENCH_STATS"
}

bench_measure_serial() { # <idx> <strategy> <hosts> <domain> <mode> <curl> <res> — via service restart
  local idx="$1"
  local st="$2"
  local hosts="$3"
  local target="$4"
  local kind="$5"
  local bin="$6"
  local res="$7"
  local patched="$STATE_DIR/strat_bench.$$.tmp"
  local ready=false
  local wait_i=0
  if build_strategy_conf "$st" "$patched" && bench_set_mode_all "$patched" "$CONFFILE"; then
    rm -f "$patched"
    echo "$st" > "$ACTIVE_FILE" 2>/dev/null
  else
    rm -f "$patched"
    return 1
  fi

  SVC_DEFER_SNAPSHOT=1 SVC_NO_ROLLBACK=1 sh "$SERVICE" restart >/dev/null 2>&1 || return 1

  while [ "$wait_i" -lt 8 ]; do
    if is_running; then ready=true; break; fi
    sleep 0.3 2>/dev/null || sleep 1
    wait_i=$((wait_i + 1))
  done
  [ "$ready" = "true" ] || return 1

  setup_probe_app_rule
  local sb=""
  local sa=""
  sb=$(bench_queue_seq "$NFQUEUE_NUM")
  [ "$kind" = "curl" ] && detect_pq_curve "$bin"
  : > "$res"
  if [ -z "$target" ]; then
    bench_screen "$kind" "$bin" "$res" "$idx" || return 0
  fi
  bench_hosts_probe "$kind" "$bin" "$hosts" "$res"
  sa=$(bench_queue_seq "$NFQUEUE_NUM")
  if [ -n "$sb" ] && [ -n "$sa" ] && [ "$sa" -le "$sb" ]; then
    if grep -q '[[:space:]]ok[[:space:]]' "$res" 2>/dev/null; then
      : > "$res"
      printf 'all\t1\tfail queue_bypass\n' >> "$res"
    fi
  fi
  return 0
}

bench_slot_probe() { # <ports> <idx> <res> <hosts> <domain> <mode> <curl>
  PROBE_LOCAL_PORT="$1"
  PROBE_FORCE_IPV4="${BENCH_FORCE_IPV4:-0}"
  # Match rule output both with and without leading space
  [ "$IPV6_ENABLED" = "0" ] && PROBE_FORCE_IPV4=1
  local idx="$2"
  local res="$3"
  local hosts="$4"
  local target="$5"
  local kind="$6"
  local bin="$7"
  unfreeze_process
  : > "$res"
  if [ -z "$target" ]; then
    bench_screen "$kind" "$bin" "$res" "$idx" || return 0
  fi
  bench_hosts_probe "$kind" "$bin" "$hosts" "$res"
}

# Invalidate measurements if service rules displaced benchmark jumps
bench_jump_first() { # <cmd> -> 0 if our jump precedes service jump
  local C="$1"
  local out
  local n_bench
  local n_post
  out=$($C -w -t mangle -S POSTROUTING 2>/dev/null)
# Drop results if bench instance crashed
  n_bench=$(printf '%s\n' "$out" | grep -n -- "-j $BENCH_CHAIN_OUT" | head -1 | cut -d: -f1)
  n_post=$(printf '%s\n' "$out" | grep -n -- "-j $IPT_GROUP_POST" | head -1 | cut -d: -f1)
  [ -n "$n_bench" ] || return 1
  [ -z "$n_post" ] && return 0
  [ "$n_bench" -lt "$n_post" ]
}

bench_jumps_in_order() {
  local C
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    bench_jump_first "$C" || return 1
  done
  return 0
}

bench_round_contaminated() { # round failed twice: discard stats and terminate slots
  local i
  local idx
  local st
  local res
  while IFS="$(printf '\t')" read -r i idx st res; do
    [ -z "$res" ] && continue
    case " $BENCH_ACTIVE " in *" $i "*) ;; *) continue ;; esac
    rm -f "$res"
    bench_failed "$idx" "$st" contaminated
  done < "$BENCH_ROUND"
  for i in $BENCH_ACTIVE; do
    bench_slot_stop "$i"
  done
  BENCH_ACTIVE=""
}

bench_round_run() { # <hosts> <domain> <mode> <curl> — round slot probes and parse
  local hosts="$1"
  local target="$2"
  local kind="$3"
  local bin="$4"
  local C
  local i
  local idx
  local st
  local res
  local lo
  local hi
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && { [ "$IPV6_ENABLED" = "0" ] || ! command -v ip6tables >/dev/null 2>&1; } && continue
    bench_jumps "$C"
  done
  local seq_file="$STATE_DIR/bench_seq_before.$$.tmp"
  rm -f "$seq_file"
  while IFS="$(printf '\t')" read -r i idx st res; do
    [ -z "$res" ] && continue
    case " $BENCH_ACTIVE " in *" $i "*) ;; *) continue ;; esac
    local sb
    sb=$(bench_slot_seq "$i")
    [ -n "$sb" ] && printf '%s\t%s\n' "$i" "$sb" >> "$seq_file"
    lo=$(bench_slot_lo "$i"); hi=$((lo + BENCH_PORT_WIDTH - 1))
    ( bench_slot_probe "$lo-$hi" "$idx" "$res" "$hosts" "$target" "$kind" "$bin" ) &
    BENCH_WORKERS="$BENCH_WORKERS $!"
  done < "$BENCH_ROUND"
  wait
  BENCH_WORKERS=""
  if ! bench_jumps_in_order; then
    while IFS="$(printf '\t')" read -r i idx st res; do
      [ -z "$res" ] && continue
      case " $BENCH_ACTIVE " in *" $i "*) ;; *) continue ;; esac
      rm -f "$res"
      if ! bench_slot_alive "$i"; then
        bench_slot_stop "$i"
        bench_failed "$idx" "$st" failed_start
      fi
    done < "$BENCH_ROUND"
    local live_act=""
    for i in $BENCH_ACTIVE; do
      if bench_slot_alive "$i"; then
        live_act="$live_act $i"
      fi
    done
    BENCH_ACTIVE="$live_act"
    rm -f "$seq_file"
    return 1
  fi
  while IFS="$(printf '\t')" read -r i idx st res; do
    [ -z "$res" ] && continue
    case " $BENCH_ACTIVE " in *" $i "*) ;; *) continue ;; esac
# Draining cleanup loop
    if bench_slot_alive "$i"; then
      local bypass=0
      if [ -s "$seq_file" ]; then
        local sb
        local sa
        sb=$(awk -v slot="$i" '$1 == slot { print $2; exit }' "$seq_file" 2>/dev/null)
        sa=$(bench_slot_seq "$i")
        if [ -n "$sb" ] && [ -n "$sa" ] && [ "$sa" -le "$sb" ]; then
          if grep -q '[[:space:]]ok[[:space:]]' "$res" 2>/dev/null; then
            bypass=1
          fi
        fi
      fi
      if [ "$bypass" -eq 1 ]; then
        bench_failed "$idx" "$st" queue_bypass
      else
        if [ "$idx" = "0" ] && [ -z "$target" ]; then
          bench_screen_pick "$res" "$hosts"
        fi
        bench_aggregate "$res" "$idx" "$st"
      fi
    else
      bench_failed "$idx" "$st" failed_start
    fi
    rm -f "$res"
    bench_slot_stop "$i"
  done < "$BENCH_ROUND"
  rm -f "$seq_file"
}

bench_round_finish() { # <hosts> <domain> <mode> <curl> — round with single retry
  local hosts="$1"
  local target="$2"
  local kind="$3"
  local bin="$4"
  if bench_round_run "$hosts" "$target" "$kind" "$bin"; then
    return 0
  fi
# Drain residual jump rules
  printf 'BENCH_WARN\tround_rerecorded\n'
  if bench_round_run "$hosts" "$target" "$kind" "$bin"; then
    return 0
  fi
  printf 'BENCH_WARN\tround_contaminated\n'
  bench_round_contaminated
  return 1
}

bench_round_activate_and_finish() { # <hosts> <domain> <mode> <curl>
  local hosts="$1"
  local target="$2"
  local kind="$3"
  local bin="$4"
  local i
  local idx
  local st
  local res
  wait
  BENCH_WORKERS=""
  while IFS="$(printf '\t')" read -r i idx st res; do
    [ -z "$res" ] && continue
    if [ -f "$STATE_DIR/bench_slot.$i.ready.$$" ]; then
      rm -f "$STATE_DIR/bench_slot.$i.ready.$$"
      if bench_slot_rules "$i"; then
        BENCH_ACTIVE="$BENCH_ACTIVE $i"
        continue
      fi
    fi
    bench_slot_stop "$i"
    bench_failed "$idx" "$st" failed_start
  done < "$BENCH_ROUND"
  bench_round_finish "$hosts" "$target" "$kind" "$bin"
}

bench_parallel_run() { # <slots> <strat_list> <hosts> <domain> <mode> <curl>
  local nslots="$1"
  local list="$2"
  local hosts="$3"
  local target="$4"
  local kind="$5"
  local bin="$6"
  local i=0
  local idx
  local st
  local res
  [ "$kind" = "curl" ] && detect_pq_curve "$bin"
  bench_chains_up || return 1
  while IFS="$(printf '\t')" read -r idx st; do
    [ -z "$st" ] && continue
    [ "$i" = "0" ] && bench_round_reset
    printf 'BENCH_RUN\t%s\t%s\t%s\n' "$idx" "$st" "$BENCH_TOTAL"
    res="$STATE_DIR/bench_res.$idx.$$.tmp"
    printf '%s\t%s\t%s\t%s\n' "$i" "$idx" "$st" "$res" >> "$BENCH_ROUND"
    rm -f "$STATE_DIR/bench_slot.$i.ready.$$"
    (
      if bench_slot_start "$i" "$st"; then
        : > "$STATE_DIR/bench_slot.$i.ready.$$"
      else
        bench_slot_stop "$i"
      fi
    ) &
    BENCH_WORKERS="$BENCH_WORKERS $!"
    i=$((i + 1))
    if [ "$i" -ge "$nslots" ]; then
      bench_round_activate_and_finish "$hosts" "$target" "$kind" "$bin" || true
      i=0
    fi
  done < "$list"
  if [ "$i" -gt 0 ]; then
    bench_round_activate_and_finish "$hosts" "$target" "$kind" "$bin" || true
  fi
  bench_chains_down
  return 0
}

_bench_pre_ok() { # <code_file> -> prints 1 if HTTP 2xx/3xx, 0 otherwise
  local c
  c=$(tr -cd '0-9' < "$1" 2>/dev/null)
  case "$c" in
    2??|3??) printf '1' ;;
    *) printf '0' ;;
  esac
}

bench_precheck() { # <kind> <bin> <force_ipv4> <target_domain>
  local kind="$1"
  local bin="$2"
  local force_v4="${3:-0}"
  local tgt="${4:-}"
  if [ -n "$tgt" ]; then return 0; fi
  if [ -n "${MOCK_IPT_STORE:-}" ] && [ -z "${NFQWS_BENCH_PRECHECK_TEST:-}" ]; then return 0; fi
  if [ "$kind" != "curl" ] || [ -z "$bin" ]; then return 0; fi
  local pre_dir="$STATE_DIR/bench_pre.$$"
  local v4=""
  if [ "$force_v4" = "1" ]; then v4="-4"; fi
  rm -rf "$pre_dir" 2>/dev/null
  if ! mkdir -p "$pre_dir" 2>/dev/null; then return 0; fi

  "$bin" -s $v4 -o /dev/null -w '%{http_code}' -m 3 --connect-timeout 2 "http://ya.ru/" > "$pre_dir/ya" 2>/dev/null &
  local p1=$!
  "$bin" -s $v4 -o /dev/null -w '%{http_code}' -m 3 --connect-timeout 2 "http://www.google.com/generate_204" > "$pre_dir/g80" 2>/dev/null &
  local p2=$!
  "$bin" -s -k $v4 -o /dev/null -w '%{http_code}' -m 3 --connect-timeout 2 "https://www.google.com/generate_204" > "$pre_dir/g443" 2>/dev/null &
  local p3=$!
  "$bin" -s $v4 -o /dev/null -w '%{http_code}' -m 3 --connect-timeout 2 "http://cloudflare.com/" > "$pre_dir/cf80" 2>/dev/null &
  local p4=$!
  wait "$p1" "$p2" "$p3" "$p4" 2>/dev/null

  local r_ya r_g80 r_g443 r_cf80
  r_ya=$(_bench_pre_ok "$pre_dir/ya")
  r_g80=$(_bench_pre_ok "$pre_dir/g80")
  r_g443=$(_bench_pre_ok "$pre_dir/g443")
  r_cf80=$(_bench_pre_ok "$pre_dir/cf80")
  rm -rf "$pre_dir" 2>/dev/null

  if [ "$r_ya" = "1" ]; then
    if [ "$r_g80" = "0" ] && [ "$r_g443" = "0" ] && [ "$r_cf80" = "0" ]; then
      printf 'BENCH_WARN\twhitelist\n'
    elif [ "$r_g80" = "0" ] || [ "$r_cf80" = "0" ]; then
      printf 'BENCH_WARN\twave\n'
    fi
  fi
  return 0
}

bench_restore() { # <backup> <strategy> <originally-running>
  local tmp="$CONFFILE.restore.$$"
  if ! cp -f "$1" "$tmp" || ! mv -f "$tmp" "$CONFFILE"; then
    rm -f "$tmp"; return 1
  fi
  printf '%s\n' "$2" > "$ACTIVE_FILE" || return 1
  if [ "$3" = true ]; then
    sh "$SERVICE" restart >/dev/null 2>&1 || return 1
    is_running || return 1
  else
    SVC_KEEP_PAUSE=1 sh "$SERVICE" stop >/dev/null 2>&1 || return 1
  fi
  rm -f "$1"
}

# Record while the measured strategy is active, then emit the winning row.
bench_check_quic() {
  local host="${target_domain:-www.youtube.com}" qr result
  [ "$kind" = curl ] || return 0
  qr=$(probe_attempt "$kind" "$bin" "$host" 4)
  case "${qr%% *}" in
    fail) result="$(printf 'blocked\tescalated')" ;;
    ok) result=ok ;;
    *) return 0 ;;
  esac
  printf 'BENCH_QUIC\t%s\t%s\n' "$host" "$result" > "$STATE_DIR/bench_quic.$$.$1"
}

cmd_bench_strategies() {
  local target_domain=""
  local strategies_csv=""
  local pos=0
  local arg
  BENCH_FAST=0
  while [ $# -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
      --fast) BENCH_FAST=1 ;;
      --full) BENCH_FAST=0 ;;
      --strategies=*) strategies_csv="${arg#--strategies=}" ;;
      *)
        pos=$((pos + 1))
        if [ "$pos" -eq 1 ]; then
          target_domain="$arg"
        elif [ "$pos" -eq 2 ] && [ -z "$strategies_csv" ]; then
          strategies_csv="$arg"
        fi
        ;;
    esac
  done
  if [ -n "$target_domain" ]; then
    target_domain=$(printf '%s' "$target_domain" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#/.*##; s/:[0-9]*$//; s/^www\.//')
    case "$target_domain" in ''|*[!a-z0-9.-]*) echo "Некорректный домен" >&2; return 1 ;; esac
  fi

  local strat_list="$STATE_DIR/bench_strats.$$.tmp"
  mkdir -p "$STATE_DIR"
  : > "$strat_list"
  : > "$strat_list.raw"
  if [ -n "$strategies_csv" ]; then
    local req_st
    printf '%s\n' "$strategies_csv" | tr ',' '\n' > "$strat_list.csv"
    while IFS= read -r req_st; do
      [ -z "$req_st" ] && continue
      case "$req_st" in
        default) ;;
        imp:*)
          strategy_name_ok "${req_st#imp:}" || continue
          strategy_file "$req_st" >/dev/null 2>&1 || continue
          ;;
        *)
          strategy_name_ok "$req_st" || continue
          strategy_file "$req_st" >/dev/null 2>&1 || continue
          ;;
      esac
      grep -qxF "$req_st" "$strat_list.raw" 2>/dev/null && continue
      printf '%s\n' "$req_st" >> "$strat_list.raw"
    done < "$strat_list.csv"
    rm -f "$strat_list.csv"
    if [ ! -s "$strat_list.raw" ]; then
      rm -f "$strat_list" "$strat_list.raw"
      echo "Нет выбранных или доступных стратегий для тестирования" >&2
      return 1
    fi
  else
    { printf 'default\n'; list_strategies 2>/dev/null | cut -f1 | tr -d '\r' | grep -v '^default$'; } > "$strat_list.raw"
  fi

  local tool
  local kind
  local bin
  local orig_strat=""
  local orig_running=false
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  printf 'tool\t%s\n' "$kind"
  [ "$kind" = "none" ] && { rm -f "$strat_list" "$strat_list.raw"; echo done; return 0; }

  probe_claim || { rm -f "$strat_list" "$strat_list.raw"; return 1; }
  local backup="$STATE_DIR/bench_orig.$$.conf"
  if [ -f "$backup" ]; then
    probe_release
    rm -f "$strat_list" "$strat_list.raw"
    echo "Сохранён предыдущий резерв: $backup" >&2
    return 1
  fi
  local b_idx b_name b_ok b_total b_avg b_yt b_dc
  BENCH_PARALLEL_TRIED=0
  BENCH_STATS="$STATE_DIR/bench_stats.$$.tmp"
  BENCH_ROUND="$STATE_DIR/bench_round.$$.tmp"
  BENCH_SCREEN_FILE="$STATE_DIR/bench_screen_hosts.$$.tmp"
  : > "$BENCH_STATS"
  : > "$BENCH_ROUND"
  rm -f "$BENCH_SCREEN_FILE"

  BENCH_FORCE_IPV4=0
  if [ "$IPV6_ENABLED" = "0" ]; then
    BENCH_FORCE_IPV4=1
  elif has_ip; then
    if ! "${NFQWS_IP_BIN:-ip}" -6 route show default 2>/dev/null | grep -q .; then
      BENCH_FORCE_IPV4=1
    fi
  fi

  bench_cleanup() {
    local cw
    for cw in $BENCH_WORKERS; do
      kill_descendants "$cw"
    done
    BENCH_WORKERS=""
    rm -rf "$STATE_DIR/bench_pre.$$" 2>/dev/null
    rm -f "$STATE_DIR/probe_bench_default.$$.list" "$STATE_DIR/probe_bench_custom.$$.list" \
          "$STATE_DIR/probe_bench_resolved.$$.list" "$BENCH_SCREEN_FILE" "$BENCH_SCREEN_FILE.tmp."* \
          "$STATE_DIR/bench_res."*".$$.tmp" "$STATE_DIR/bench_screen."*".$$.tmp"* "$STATE_DIR/strat_bench.$$.tmp" \
          "$STATE_DIR/bench_slot."*".ready.$$" "$STATE_DIR/bench_baseline_res.$$.tmp" \
          "$STATE_DIR/bench_seq_before.$$.tmp" "$STATE_DIR/bench_quic.$$."* "$backup.tmp" \
          "$BENCH_STATS" "$BENCH_ROUND" "$strat_list" "$strat_list.raw" "$strat_list.csv"
    if [ "$BENCH_PARALLEL_TRIED" = "1" ]; then
      bench_purge
    else
      bench_wakelock_release
    fi
    cleanup_probe_app_rule
    local rc=0
    if [ -f "$backup" ]; then
      bench_restore "$backup" "$orig_strat" "$orig_running" || rc=1
    fi
    probe_release
    return "$rc"
  }
  trap 'trap - EXIT; bench_cleanup; exit 130' INT TERM
  trap 'bench_cleanup' EXIT

  unfreeze_process "$$"
  bench_wakelock_acquire

  orig_strat=$(get_current_strategy)
  if is_running; then orig_running=true; fi
  if ! cp -f "$CONFFILE" "$backup.tmp" || ! mv -f "$backup.tmp" "$backup"; then
    trap - EXIT INT TERM
    bench_cleanup
    echo "Не удалось создать резервную копию" >&2
    return 1
  fi

  local bench_hosts_file="$LISTS_DIR/probe_bench.list"
  if [ -n "$target_domain" ]; then
    target_domain=$(resolve_probe_target "$target_domain")
    bench_hosts_file="$STATE_DIR/probe_bench_custom.$$.list"
    printf '%s\n' "$target_domain" > "$bench_hosts_file"
  elif [ ! -f "$bench_hosts_file" ] || [ ! -s "$bench_hosts_file" ]; then
    bench_hosts_file="$STATE_DIR/probe_bench_default.$$.list"
    local gv_def
    gv_def=$(resolve_probe_target "googlevideo.com")
    printf '%s\n' \
      www.youtube.com "$gv_def" discord.com gateway.discord.gg \
      x.com instagram.com rutracker.org meduza.io www.torproject.org cloudflare.com \
      > "$bench_hosts_file"
  elif grep -Eq '^(www\.)?googlevideo\.com$' "$bench_hosts_file" 2>/dev/null; then
    local gv_def
    local resolved_list="$STATE_DIR/probe_bench_resolved.$$.list"
    local h_line
    gv_def=$(resolve_probe_target "googlevideo.com")
    : > "$resolved_list"
    while IFS= read -r h_line; do
      case "$h_line" in
        googlevideo.com|www.googlevideo.com) printf '%s\n' "$gv_def" ;;
        *) printf '%s\n' "$h_line" ;;
      esac
    done < "$bench_hosts_file" > "$resolved_list"
    bench_hosts_file="$resolved_list"
  fi

  local st
  BENCH_TOTAL=0
  while IFS= read -r st; do
    [ -z "$st" ] && continue
    printf '%s\t%s\n' "$BENCH_TOTAL" "$st" >> "$strat_list"
    BENCH_TOTAL=$((BENCH_TOTAL + 1))
  done < "$strat_list.raw"
  rm -f "$strat_list.raw"

  printf 'BENCH_START\t%s\n' "$BENCH_TOTAL"
  bench_precheck "$kind" "$bin" "$BENCH_FORCE_IPV4" "$target_domain"

  local nslots=0
  local p
  p=$(bench_parallel_possible "$kind" "$bin") || p=""
  nslots="${p%% *}"; BENCH_PORT_BASE="${p#* }"
  case "$nslots" in ''|*[!0-9]*) nslots=0 ;; esac
  case "$BENCH_PORT_BASE" in ''|*[!0-9]*) nslots=0 ;; esac

  if [ "$nslots" -gt 0 ]; then
    BENCH_PARALLEL_TRIED=1
    bench_purge keep_awake
    printf 'BENCH_MODE\tparallel\t%s\n' "$nslots"
    bench_parallel_run "$nslots" "$strat_list" "$bench_hosts_file" "$target_domain" "$kind" "$bin" || nslots=0
  fi

  if [ "$nslots" = "0" ]; then
    printf 'BENCH_MODE\tserial\n'
    local idx
    local res
    while IFS="$(printf '\t')" read -r idx st; do
      [ -z "$st" ] && continue
      printf 'BENCH_RUN\t%s\t%s\t%s\n' "$idx" "$st" "$BENCH_TOTAL"
      res="$STATE_DIR/bench_res.$idx.$$.tmp"
      if bench_measure_serial "$idx" "$st" "$bench_hosts_file" "$target_domain" "$kind" "$bin" "$res"; then
        bench_aggregate "$res" "$idx" "$st"
        bench_best_read
        if [ "$b_idx" = "$idx" ]; then bench_check_quic "$idx"; fi
      else
        bench_failed "$idx" "$st" failed_start
      fi
      rm -f "$res"
    done < "$strat_list"
  fi

  bench_best_read
# Verified re-check runs sequentially with full 3-proto depth through main service
  if [ "$nslots" -gt 0 ] && [ "$b_idx" != "-" ]; then
    local vi
    local vname
    local vres
    BENCH_FAST=0
    BENCH_VERIFY_PHASE=1
    BENCH_VERIFIED=""
    for vi in $(bench_top_indices "$BENCH_VERIFY_MAX"); do
      vname=$(awk -F'\t' -v i="$vi" '$1 == i { print $2; exit }' "$BENCH_STATS")
      printf 'BENCH_VERIFY\t%s\t%s\n' "$vi" "$vname"
      vres="$STATE_DIR/bench_res.verify.$$.tmp"
      if bench_measure_serial "$vi" "$vname" "$bench_hosts_file" "$target_domain" "$kind" "$bin" "$vres"; then
        bench_aggregate "$vres" "$vi" "$vname"
        bench_check_quic "$vi"
      else
        bench_failed "$vi" "$vname" failed_start
      fi
      rm -f "$vres"
      BENCH_VERIFIED="$BENCH_VERIFIED $vi"
    done
    BENCH_VERIFY_PHASE=0
  fi
  bench_best_read

  if [ "$b_ok" -gt 0 ] && [ -f "$STATE_DIR/bench_quic.$$.$b_idx" ]; then
    cat "$STATE_DIR/bench_quic.$$.$b_idx"
  fi

  if [ "$b_idx" != "-" ] && ! bench_strategy_gw_ok "$b_name"; then
    printf 'BENCH_WARN\tgw_unprimed\t%s\n' "$b_name"
  fi
  trap - EXIT
  local interrupted=0 cleanup_rc=0
  trap 'interrupted=1' INT TERM
  bench_cleanup || cleanup_rc=$?
  trap - INT TERM
  if [ "$cleanup_rc" != 0 ]; then
    echo "Не удалось восстановить конфигурацию. Резерв: $backup" >&2
    return 1
  fi
  [ "$interrupted" = 0 ] || return 130
  printf 'BENCH_BEST\t%s\t%s\t%s\t%s\t%s\t%s\n' "$b_name" "$b_ok" "$b_total" "$b_avg" "$b_yt" "$b_dc"
}
