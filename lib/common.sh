#!/system/bin/sh
[ -n "$MODDIR" ] || { echo "MODDIR is not set" >&2; return 1 2>/dev/null || exit 1; }

: "${CONFDIR:=/data/adb/nfqws2}"
CONFFILE="$CONFDIR/nfqws2.conf"
LISTS_DIR="$CONFDIR/lists"
STATE_DIR="$CONFDIR/state"
LOG_DIR="$CONFDIR/logs"
STRATEGIES_DIR="$MODDIR/strategies"
USER_STRATEGIES_DIR="$CONFDIR/strategies"
IMPORTS_DIR="$CONFDIR/imports"

LUA_DIR="$MODDIR/lua"
BLOBS_DIR="$MODDIR/blobs"
NFQWS_BIN="$MODDIR/bin/nfqws2"

PIDFILE="$STATE_DIR/nfqws2.pid"
WD_PIDFILE="$STATE_DIR/watchdog.pid"
WN_PIDFILE="$STATE_DIR/netwatch.pid"
WL_PIDFILE="$STATE_DIR/wlwatch.pid"
WL_FILE="$STATE_DIR/whitelist"                  # carrier whitelisting active timestamp
DESIRED_FILE="$STATE_DIR/desired"
ARGS_FILE="$STATE_DIR/last.args"
FW_SIG_FILE="$STATE_DIR/fw_sig"
APP_UIDS_FILE="$STATE_DIR/app_uids"
SERVICE_LOG="$LOG_DIR/service.log"
NFQWS_LOG="$LOG_DIR/nfqws2.log"
ACTIVE_FILE="$STATE_DIR/active_strategy"

# Release-shipped lists; .pending = newer version kept aside due to user edits
LISTS_PENDING_DIR="$LISTS_DIR/.pending"

# Home Wi-Fi: bypass pauses on these networks (HOME_WIFI=1)
HOME_FILE="$CONFDIR/home_wifi.list"
HOME_PAUSED_FILE="$STATE_DIR/home_paused"      # paused by home network; holds SSID
HOME_OVERRIDE_FILE="$STATE_DIR/home_override"  # user re-enabled on this network
SMART_DIR="$CONFDIR/smart"                     # smart mode: network training (<net>.tsv)
SMART_NET_FILE="$STATE_DIR/smart_net"          # current network ID or offline
SMART_NET_LAST="$STATE_DIR/smart_net_last"     # last real network ID (excluding offline)
IDLE_FILE="$STATE_DIR/idle"                    # sleep when traffic is idle
IDLE_AFTER=600
IDLE_KBPS=5
HELPER_BIN="$MODDIR/bin/nfqws2-helper"
SMART_LEARN_FILE="$STATE_DIR/smart_learn"      # background learning state
SMART_LEARN_EVERY=120                          # seconds between learning attempts
SMART_TURBO_FILE="$STATE_DIR/smart_turbo"      # fast learning expiration
SMART_TURBO_EVERY=15
SK_PIDFILE="$STATE_DIR/smartkill.pid"          # smart mode stuck connection reset
SMART_KILL_FILE="$STATE_DIR/smart_kill"        # written by orchestrator: "4|6 ip local-port"

# VPN pause: bypass pauses while a VPN interface is active (VPN_PAUSE=1);
# the reason is recorded as @vpn inside HOME_PAUSED_FILE

MARK_EXCLUDE="0x20000000/0x20000000"
MARK_INCLUDE="0x10000000/0x10000000"
MARK_PROCESSED="0x40000000/0x40000000"
# NAT fix: the packet mark is cleared in mangle before nat runs, so the fact
# "this connection was desynced" has to be saved to the connmark (bit 31)
MARK_RENAT="0x80000000/0x80000000"
# Drop incoming ICMP Time Exceeded caused by low-TTL fake packets (bit 20)
MARK_TTL_ICMP="0x00100000/0x00100000"

IPT_GROUP_POST="nfqws_post"
IPT_GROUP_PRE="nfqws_pre"
IPT_GROUP_NAT="nfqws_nat"
IPT_GROUP_QOUT="nfqws_qout"
IPT_GROUP_QIN="nfqws_qin" # like QOUT, for incoming when connbytes is missing
IPT_GROUP_APP="nfqws_app"
IPT_GROUP_FWD="nfqws_fwd"
IPT_GROUP_MQ="nfqws_mquic"     # filter: reject Meta QUIC immediately (META_QUIC_REJECT)

# Meta networks (Instagram, Facebook, WhatsApp): AS32934
META_NET4="157.240.0.0/16 31.13.24.0/21 31.13.64.0/18 57.144.0.0/14 163.70.128.0/17 129.134.0.0/16 69.171.224.0/19 173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 66.220.144.0/20 69.63.176.0/20 102.132.96.0/20 204.15.20.0/22 45.64.40.0/22"
META_NET6="2a03:2880::/32"

# Telegram networks: CIDR ranges for calls bypass
TG_NET4="91.105.192.0/23 91.108.4.0/22 91.108.8.0/22 91.108.12.0/22 91.108.16.0/22 91.108.20.0/22 91.108.56.0/22 95.161.64.0/20 149.154.160.0/20 185.76.151.0/24"
TG_NET6="2001:67c:4e8::/48 2001:b28:f23c::/48 2001:b28:f23d::/48 2001:b28:f23f::/48 2a0a:f280::/32"

NET_STRATEGIES_DIR="$CONFDIR/net_strategies"
IPT_CAP_CACHE="$STATE_DIR/iptables-capabilities"
LIST_COUNTS_CACHE="$STATE_DIR/list_counts.cache"
SNAPSHOT_DIR="$STATE_DIR/snapshot_working"
GOOGLEVIDEO_CACHE_FILE="$STATE_DIR/googlevideo_cdn.txt"
TG_AFFINITY_FILE="$STATE_DIR/tg_affinity.json"
TETHER_OFFLOAD_STATE="$STATE_DIR/tether_offload_orig"
FW_RESTORE_DIR="$STATE_DIR/firewall-restore"


CNT_OUT_MASK=0x0f000000
CNT_OUT_STEP=16777216
CNT_IN_MASK=0x000f0000   # bits 16-19, apart from out counter (24-27) and MARK_* (28-30)
CNT_IN_STEP=65536        # 1<<16

# dirs usually exist; builtin test avoids forking mkdir (sourced on every nfqws2-ctl call)
if [ ! -d "$LISTS_DIR" ] || [ ! -d "$STATE_DIR" ] || [ ! -d "$LOG_DIR" ] || [ ! -d "$USER_STRATEGIES_DIR" ] || [ ! -d "$NET_STRATEGIES_DIR" ]; then
  mkdir -p "$LISTS_DIR" "$STATE_DIR" "$LOG_DIR" "$USER_STRATEGIES_DIR" "$NET_STRATEGIES_DIR" 2>/dev/null
fi

set_defaults() {
  : "${ISP_INTERFACE:=}"
  : "${IFACE_EXCLUDE:=lo tun+ tap+ wg+ awg+ vpn+ warp+ ppp+ ipsec+ tailscale+ ifb+ dummy+}"
  : "${IPV6_ENABLED:=1}"
  : "${TCP_PORTS=80,443,1984,2053,2083,2087,2096,5222,8443}"
  : "${UDP_PORTS=443,590:600,1400,3478:3481,5349,19294:19344,49152:65535}"
  : "${NFQUEUE_NUM:=300}"
  : "${NFQWS_USER:=root}"
  : "${LOG_LEVEL:=0}"
  : "${AUTOSTART:=1}"
  : "${WATCHDOG:=1}"
  : "${BLOCK_QUIC:=0}"
  : "${NAT_FIX:=1}"
  : "${APP_MODE:=off}"
  : "${LOG_MAX_KB:=512}"
  : "${PKT_LIMIT_OUT:=15}"
  : "${PKT_LIMIT_IN:=15}"
  : "${WAKELOCK:=0}"
  : "${HOME_WIFI:=0}"
  : "${ENABLE_HOTSPOT:=1}"
  : "${NET_STRATEGY:=0}"
  : "${VPN_PAUSE:=0}"
  : "${META_QUIC_REJECT:=1}"
  : "${CALLS_BYPASS:=0}"
  : "${TCP_MSS_CLAMP:=0}"
  : "${AUTO_PORTS:=0}"
  # opt-in: wlwatch probes the network periodically, and WL_PAUSE=1 keeps the
  # watchdog alive through watchers_wanted() even when WATCHDOG=0
  : "${WL_PAUSE:=0}"
  : "${SMART_LEARN:=1}"
  : "${CPU_AFFINITY:=1}"
  : "${FILTER_TTL_ICMP:=1}"
}

log_msg() {
  local line="[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)] $*"
  echo "$line"
  echo "$line" >> "$SERVICE_LOG" 2>/dev/null
  if command -v log >/dev/null 2>&1; then
    log -t nfqws "$*" 2>/dev/null
  fi
}

sync_lists_and_blobs() {
  local sdir
  # builtin dir check avoids a fork on every netwatch tick and nfqws2-ctl call
  if ! [ -d "$LISTS_DIR" ] || ! [ -d "$LOG_DIR" ] || ! [ -d "$STATE_DIR" ]; then
    mkdir -p "$LISTS_DIR" "$CONFDIR" "$LOG_DIR" "$STATE_DIR" "$CONFDIR/strategy-catalogs" "$CONFDIR/strategies/replaced" 2>/dev/null
  fi

  for sdir in "$MODDIR/lists" "$MODDIR/defaults/lists"; do
    if [ -d "$sdir" ]; then
      for f in "$sdir"/*; do
        [ -f "$f" ] || continue
        local bname="${f##*/}"
        [ -f "$LISTS_DIR/$bname" ] || cp -f "$f" "$LISTS_DIR/$bname"
      done
    fi
  done

  if [ -d "$MODDIR/strategy-catalogs" ]; then
    [ -d "$CONFDIR/strategy-catalogs" ] || mkdir -p "$CONFDIR/strategy-catalogs" 2>/dev/null
    for f in "$MODDIR/strategy-catalogs"/*; do
      [ -f "$f" ] || continue
      local bname="${f##*/}"
      [ -f "$CONFDIR/strategy-catalogs/$bname" ] || cp -f "$f" "$CONFDIR/strategy-catalogs/$bname"
    done
  fi
}

archive_replaced_preset() {
  local p="$1"
  [ -f "$p" ] || return 0
  local bname="${p##*/}"
  local ts
  ts=$(date '+%Y%m%d_%H%M%S' 2>/dev/null || echo "$$")
  local rep_dir="$CONFDIR/strategies/replaced"
  mkdir -p "$rep_dir" 2>/dev/null
  cp -f "$p" "$rep_dir/${bname%.conf}.$ts.conf" 2>/dev/null || true
}

catalog_file() { # <category>
  local cat="$1"
  case "$cat" in
    tcp_tls|tcp_http|udp_quic|udp_voice) ;;
    *) return 1 ;;
  esac
  if [ -f "$CONFDIR/strategy-catalogs/$cat.list" ]; then
    echo "$CONFDIR/strategy-catalogs/$cat.list"
  else
    if [ -f "$MODDIR/strategy-catalogs/$cat.list" ]; then
      echo "$MODDIR/strategy-catalogs/$cat.list"
    else
      return 1
    fi
  fi
}


rotate_file() {
  local f="$1" max="$2" sz tmp
  [ -f "$f" ] || return 0
  sz=$(wc -c < "$f" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) return 0 ;; esac
  [ "$sz" -gt "$max" ] || return 0
  tmp="$f.tmp.$$"
  tail -c $((max / 2)) "$f" > "$tmp" 2>/dev/null && cat "$tmp" > "$f" 2>/dev/null
  rm -f "$tmp"
}

rotate_logs() {
  local max=$(( ${LOG_MAX_KB:-512} * 1024 )) f
  for f in "$SERVICE_LOG" "$NFQWS_LOG" "$LOG_DIR/auto.log"; do rotate_file "$f" "$max"; done
  f="$LOG_DIR/nfqws2-debug.log"
  if [ "$1" = "start" ]; then
    # truncate when debug on, rotate when off; && ... || would rotate on failed truncate
    if [ "$LOG_LEVEL" = "1" ]; then
      : > "$f" 2>/dev/null
    else
      rotate_file "$f" "$max"
    fi
  else
    rotate_file "$f" "$max"
  fi
}

# The config is sourced as shell, so validation must guarantee that the file is
# nothing but assignments: comments and blank lines, then KEY=value where the
# value is a quoted string (may span lines) or a bare word without shell
# metacharacters. Anything else would turn an imported or restored file into
# code running as root.
validate_conf() {
  awk '
    BEGIN {
      split("PATH IFS ENV BASH_ENV SHELLOPTS BASHOPTS GLOBIGNORE CDPATH FIGNORE PROMPT_COMMAND TMPDIR HOME PS1 PS2 PS3 PS4 CONFDIR MODDIR STATE_DIR LOG_DIR LISTS_DIR STRATEGIES_DIR USER_STRATEGIES_DIR IMPORTS_DIR BLOBS_DIR LUA_DIR NFQWS_BIN PIDFILE WD_PIDFILE WN_PIDFILE WL_PIDFILE SK_PIDFILE ARGS_FILE ACTIVE_FILE HOME_FILE FW_SIG_FILE SERVICE_LOG NFQWS_LOG SNAPSHOT_DIR IPT_CAP_CACHE LIST_COUNTS_CACHE FW_RESTORE_DIR LISTS_PENDING_DIR NET_STRATEGIES_DIR SMART_DIR", _bad, " ")
      for (_i in _bad) BAD[_bad[_i]] = 1
      SAFE = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.,:/=+@%*^~${}-"
      SQ = sprintf("%c", 39)
      st = "BOL"; bad = 0; name = ""
    }
    function fail(msg) {
      if (!bad) printf "line %d: %s\n", NR, msg
      bad = 1
      exit 1
    }
    {
      line = $0
      gsub(/\r/, "", line)
      n = length(line)
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (c == "`") fail("backtick is forbidden")
        if (c == "$" && substr(line, i + 1, 1) == "(") fail("$( is forbidden")
        if (st == "BOL") {
          if (c == "#") { st = "COMMENT"; break }
          if (c == " " || c == "\t") continue
          if (c ~ /[A-Za-z_]/) { name = c; st = "NAME"; continue }
          fail("expected KEY=value")
        }
        if (st == "COMMENT") break
        if (st == "NAME") {
          if (c ~ /[A-Za-z0-9_]/) { name = name c; continue }
          if (c == "=") {
            if (name in BAD) fail("assignment to " name " is not allowed")
            if (name ~ /^LD_/ || name ~ /^PYTHON/ || name ~ /^PERL/) fail("assignment to " name " is not allowed")
            st = "PRE"; continue
          }
          fail("expected = after " name)
        }
        if (st == "PRE") {
          if (c == "\"") { st = "DQ"; continue }
          if (c == SQ) { st = "SQ"; continue }
          if (c == " " || c == "\t") { st = "AFTER"; continue }
          st = "UNQ"
        }
        if (st == "UNQ") {
          if (index(SAFE, c) > 0) continue
          if (c == " " || c == "\t") { st = "AFTER"; continue }
          fail("character " c " is not allowed in an unquoted value")
        }
        if (st == "DQ") {
          if (c == "\\") { i++; continue }
          if (c == "\"") { st = "AFTER"; continue }
          continue
        }
        if (st == "SQ") {
          if (c == SQ) { st = "AFTER"; continue }
          continue
        }
        if (st == "AFTER") {
          if (c == " " || c == "\t") continue
          if (c == "#") { st = "COMMENT"; break }
          fail("unexpected text after the value")
        }
      }
      if (st == "DQ" || st == "SQ") next   # quoted value continues on the next line
      if (st == "NAME") fail("expected = after " name)
      st = "BOL"
    }
    END {
      if (st == "DQ" || st == "SQ") {
        if (!bad) {
          printf "line %d: unterminated quote\n", NR
          bad = 1
        }
      }
      exit bad ? 1 : 0
    }
  ' "$1"
}

# Smart mode is a module strategy: its active configuration is kept in sync with the module.
# When a new layout is released (SMART_CONF_VER in strategies/smart.conf), the active configuration
# is rebuilt with user settings preserved (USER_KEYS). If the user created a custom copy in
# $USER_STRATEGIES_DIR/smart.conf, we do not touch it.
smart_conf_sync() {
  local want have tmp="$STATE_DIR/smart_sync.$$"
  [ "$(head -n 1 "$ACTIVE_FILE" 2>/dev/null | tr -d '\r\n')" = smart ] || return 0
  [ -f "$USER_STRATEGIES_DIR/smart.conf" ] && return 0
  sh -n "$CONFFILE" >/dev/null 2>&1 || return 0
  want=$(SMART_CONF_VER=; . "$STRATEGIES_DIR/smart.conf" >/dev/null 2>&1; echo "$SMART_CONF_VER")
  have=$(SMART_CONF_VER=; . "$CONFFILE" >/dev/null 2>&1; echo "$SMART_CONF_VER")
  if [ -z "$want" ] || [ "$want" = "$have" ]; then return 0; fi
  if render_strategy smart > "$tmp.raw" 2>/dev/null && [ -s "$tmp.raw" ] &&
     merge_user_keys "$tmp.raw" "$CONFFILE" > "$tmp" && validate_conf "$tmp" >/dev/null 2>&1; then
    cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
    mv -f "$tmp" "$CONFFILE" && chmod 0644 "$CONFFILE"
    log_msg "Smart mode: config updated to layout $want"
  fi
  rm -f "$tmp" "$tmp.raw"
}

load_conf() {
  sync_lists_and_blobs
  if [ ! -f "$CONFFILE" ]; then
    cp -f "$MODDIR/defaults/nfqws2.conf" "$CONFFILE" 2>/dev/null
  fi
  local err
  err=$(validate_conf "$CONFFILE" 2>&1) || {
    log_msg "Config $CONFFILE contains errors: $err"
    . "$MODDIR/defaults/nfqws2.conf"
    set_defaults
    return 1
  }
  smart_conf_sync
  . "$CONFFILE"
  set_defaults
  return 0
}

validate_args_conf() {
  local v var
  for var in NFQWS_BASE_ARGS NFQWS_ARGS NFQWS_ARGS_QUIC NFQWS_ARGS_UDP NFQWS_EXTRA_ARGS NFQWS_ARGS_IPSET; do
    eval "v=\$$var"
    case "$v" in
      *--new*) echo "--new cannot be used in $var. Use NFQWS_ARGS_CUSTOM"; return 1 ;;
    esac
  done
  return 0
}

# A conf can arrive from outside the module (a restored backup, an imported
# file) while nfqws2 runs as root, so the arguments that make it load code or
# write files must point inside the module or its config directory. Values are
# read from a sourced copy, so $LUA_DIR and keenetic paths are already resolved.
conf_trusted_paths_ok() { # <conf file> -> prints offenders, 0 when all are trusted
  [ -f "$1" ] || return 1
  local args
  args=$(
    NFQWS_BASE_ARGS=""
    NFQWS_ARGS=""
    NFQWS_ARGS_QUIC=""
    NFQWS_ARGS_UDP=""
    NFQWS_ARGS_IPSET=""
    NFQWS_ARGS_CUSTOM=""
    NFQWS_EXTRA_ARGS=""
    . "$1" >/dev/null 2>&1 || exit 1
    printf '%s\n' "$NFQWS_BASE_ARGS" "$NFQWS_ARGS" "$NFQWS_ARGS_QUIC" \
      "$NFQWS_ARGS_UDP" "$NFQWS_ARGS_IPSET" "$NFQWS_ARGS_CUSTOM" "$NFQWS_EXTRA_ARGS"
  ) || return 1
  printf '%s\n' "$args" | awk -v roots="$MODDIR/ $CONFDIR/" '
    BEGIN { n = split(roots, root, " "); bad = 0 }
    {
      s = $0
      while (match(s, /--(lua-init|lua-exec|debug|pidfile)=@?[^ 	]+/)) {
        p = substr(s, RSTART, RLENGTH)
        s = substr(s, RSTART + RLENGTH)
        sub(/^--[a-z-]+=@/, "", p)
        sub(/^--pidfile=/, "", p)
        ok = 0
        if (p !~ /\.\./) for (i = 1; i <= n; i++) {
          if (substr(p, 1, length(root[i])) == root[i]) ok = 1
        }
        if (!ok) { print p; bad = 1 }
      }
    }
    END { exit bad }'
}

is_running() {
  [ -f "$PIDFILE" ] || return 1
  local pid
  pid=$(cat "$PIDFILE" 2>/dev/null)
  case "$pid" in ''|0|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  pid_is_ours "$pid"
}

# The PID in the pidfile can belong to a recycled process, or to another
# nfqws2 (a different module): both would read as "the service is running" and
# block a start forever. The process must point at our binary — as its own
# executable for a real daemon, or as the script argument (the test stub runs
# under sh). When /proc cannot be read the old check stands.
pid_is_ours() { # <pid>
  local pid="$1" bin exe argv
  [ -r "/proc/$pid/cmdline" ] || return 0
  bin=$(readlink -f "$NFQWS_BIN" 2>/dev/null)
  [ -n "$bin" ] || return 0
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
  case "$exe" in *" (deleted)") exe="${exe% (deleted)}" ;; esac
  argv=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
  case "$exe" in "$bin") return 0 ;; esac
  case " $argv " in *" $bin "*) return 0 ;; esac
  return 1
}

# PIDs of our nfqws2 (not another module's copy of the same binary name)
our_pids() {
  command -v pidof >/dev/null 2>&1 || return 0
  local p
  for p in $(pidof nfqws2 2>/dev/null); do
    pid_is_ours "$p" && printf '%s\n' "$p"
  done
}

# Lists must end with a newline: nfqws2 appends learned domains as "domain\n",
# preventing line joining if the trailing newline was missing.
ensure_eol() {
  [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ] && printf '\n' >> "$1"
  return 0
}

list_line_count() {
  [ -f "$1" ] || { printf 0; return; }
  local n
  n=$(wc -l < "$1" 2>/dev/null | tr -d ' ')
  printf '%s' "${n:-0}"
}

list_count() {
  [ -f "$1" ] || { printf 0; return; }
  local c
  c=$(grep -cv -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$1" 2>/dev/null)
  printf '%s' "${c:-0}"
}

# list_count for many files in one grep; counts space-separated, 0 if missing.
# Uses mtime+size signature cache to avoid redundant grep on 100k+ line lists.
list_counts() {
  local f out="" c r="" have="" sig cached_val cache_file="$LIST_COUNTS_CACHE"
  for f; do
    if [ -f "$f" ]; then
      sig=$(stat -c '%Y|%s' "$f" 2>/dev/null)
      cached_val=""
      if [ -n "$sig" ] && [ -f "$cache_file" ]; then
        cached_val=$(awk -F'|' -v f="$f" -v s="$sig" '$1 == f && ($2 "|" $3) == s { print $4; exit }' "$cache_file" 2>/dev/null)
      fi
      if [ -z "$cached_val" ]; then
        have="$have${have:+
}$f"
      fi
    fi
  done
  # trailing /dev/null makes grep print "name:count" even for a single file
  if [ -n "$have" ]; then
    out=$(IFS='
'; set -f; grep -cv -e '^[[:space:]]*$' -e '^[[:space:]]*#' $have /dev/null 2>/dev/null)
    out="
$out"
  fi
  for f; do
    c=0
    if [ -f "$f" ]; then
      sig=$(stat -c '%Y|%s' "$f" 2>/dev/null)
      cached_val=""
      if [ -n "$sig" ] && [ -f "$cache_file" ]; then
        cached_val=$(awk -F'|' -v f="$f" -v s="$sig" '$1 == f && ($2 "|" $3) == s { print $4; exit }' "$cache_file" 2>/dev/null)
      fi
      if [ -n "$cached_val" ]; then
        c="$cached_val"
      else
        case "$out" in *"
$f:"*) c="${out#*"
$f:"}"; c="${c%%[!0-9]*}" ;; esac
        c="${c:-0}"
        if [ -n "$sig" ]; then
          mkdir -p "$STATE_DIR" 2>/dev/null
          grep -v -F "$f|" "$cache_file" > "$cache_file.tmp.$$" 2>/dev/null || true
          printf '%s|%s|%s\n' "$f" "$sig" "$c" >> "$cache_file.tmp.$$"
          mv -f "$cache_file.tmp.$$" "$cache_file" 2>/dev/null || rm -f "$cache_file.tmp.$$"
        fi
      fi
    fi
    r="$r${r:+ }${c:-0}"
  done
  printf '%s' "$r"
}

# Rewrite keenetic paths to module dirs.
# Specific paths must be substituted before the generic /opt/etc/nfqws2.
# arg "refs": keep $LUA_DIR/... references (for stored config); no arg: expand.
rewrite_keenetic_paths() {
  local mode="${1:-}"
  local t_lua='$LUA_DIR'
  local t_blobs='$BLOBS_DIR'
  local t_lists='$LISTS_DIR'
  local t_conf='$CONFDIR'
  local t_log='$LOG_DIR'
  if [ "$mode" != "refs" ]; then
    t_lua="$LUA_DIR"
    t_blobs="$BLOBS_DIR"
    t_lists="$LISTS_DIR"
    t_conf="$CONFDIR"
    t_log="$LOG_DIR"
  fi
  sed \
    -e 's#/opt/zapret2/lua#'"$t_lua"'#g' \
    -e 's#/opt/zapret2/files/fake#'"$t_blobs"'#g' \
    -e 's#/opt/zapret2/blobs#'"$t_blobs"'#g' \
    -e 's#/opt/zapret2/lists#'"$t_lists"'#g' \
    -e 's#/opt/zapret2#'"$t_conf"'#g' \
    -e 's#/opt/var/log/zapret2.log#'"$t_log"'/nfqws2.log#g' \
    -e 's#/opt/etc/nfqws2/lua#'"$t_lua"'#g' \
    -e 's#/opt/etc/nfqws2/blobs#'"$t_blobs"'#g' \
    -e 's#/opt/etc/nfqws2/lists#'"$t_lists"'#g' \
    -e 's#/opt/etc/nfqws2#'"$t_conf"'#g' \
    -e 's#/opt/var/log#'"$t_log"'#g'
}

norm_args() {
  printf '%s\n' "$1" \
    | sed -e 's/^[[:space:]]*#.*$//' -e 's/\\//g' \
    | awk '{ for (i=1; i<=NF; i++) printf "%s ", $i } END { print "" }' \
    | rewrite_keenetic_paths \
    | sed -e 's/  */ /g; s/^ //; s/ $//'
}

app_mode_active() {
  case "$APP_MODE" in include|exclude) return 0 ;; *) return 1 ;; esac
}

# apps.list package names -> comma-separated UIDs via pm (supports multi-user / Shelter)
resolve_app_uids() {
  local f="$CONFDIR/apps.list" PM=pm
  [ -f "$f" ] || return 0
  # WebUI/root shell may lack /system/bin in PATH
  command -v pm >/dev/null 2>&1 || PM=/system/bin/pm
  command -v "$PM" >/dev/null 2>&1 || return 0
  [ -s "$f" ] || return 0

  local users u out
  users=$("$PM" list users 2>/dev/null | awk -F'[{:]' '/UserInfo/ { print $2 }')
  [ -n "$users" ] || users=0

  for u in $users; do
    out=$("$PM" list packages -U --user "$u" 2>/dev/null)
    if [ -z "$out" ] && [ "$u" = "0" ]; then
      out=$("$PM" list packages -U 2>/dev/null)
    fi
    printf '%s\n' "$out" | awk -v u="$u" '
      $1 ~ /^package:/ {
        p = tolower(substr($1, 9)); uid = $2; sub(/^uid:/, "", uid)
        if (uid ~ /^[0-9]+$/) print u, p, uid
      }'
  done | awk '
    NR == FNR {
      sub(/\r$/, "")
      sub(/^[ \t]+/, "")
      sub(/[ \t]+$/, "")
      if ($0 != "" && $0 !~ /^#/) {
        val = tolower($0)
        if (val ~ /^[0-9]+:/) uw[val] = 1
        else w[val] = 1
      }
      next
    }
    NF >= 3 {
      u = $1; p = $2; uid = $3
      if ((p in w) || ((u ":" p) in uw)) print uid
    }' "$f" - | sort -n -u | awk '{ printf "%s%s", (NR > 1 ? "," : ""), $0 }'
}

app_features_ok() {
  has_ipt_feature "$1" -m owner --uid-owner 0 -j RETURN &&
  has_ipt_feature "$1" -m connmark --mark 0x1/0x1 -j RETURN &&
  has_ipt_feature "$1" -j CONNMARK --set-xmark 0x1/0x1
}

app_uid_count() {
  local n
  [ -f "$APP_UIDS_FILE" ] || { printf 0; return; }
  n=$(tr ',' '\n' < "$APP_UIDS_FILE" 2>/dev/null | grep -cE '^[0-9]+$')
  printf '%s' "${n:-0}"
}

# 0 = app filter applied, 1 = off/not applicable, 2 = error
app_rules() {
  local CMD="$1" REAL_CMD="${FW_PROBE_CMD:-$1}" uids n chunk chunks mark
  if ! app_mode_active; then
    if [ "$CMD" != "_fw_batch_cmd" ]; then
      while $CMD -w -t mangle -D $IPT_GROUP_POST -j $IPT_GROUP_APP 2>/dev/null; do :; done
      $CMD -w -t mangle -F $IPT_GROUP_APP 2>/dev/null
      $CMD -w -t mangle -X $IPT_GROUP_APP 2>/dev/null
    fi
    rm -f "$APP_UIDS_FILE"
    return 1
  fi
  if ! app_features_ok "$REAL_CMD"; then
    [ "$REAL_CMD" = "iptables" ] && log_msg "No xt_owner/xt_CONNMARK — app filter is not applied"
    return 2
  fi
  if [ "${FW_IN_START:-0}" = "1" ] && [ "${FW_APP_UIDS_SET:-0}" = "1" ]; then
    uids="$FW_APP_UIDS"
  elif [ "${SVC_PREVALIDATED:-0}" = "1" ] && [ -s "$APP_UIDS_FILE" ] && [ ! "$CONFDIR/apps.list" -nt "$APP_UIDS_FILE" ]; then
    uids=$(cat "$APP_UIDS_FILE" 2>/dev/null)
    if [ "${FW_IN_START:-0}" = "1" ]; then
      FW_APP_UIDS="$uids"
      FW_APP_UIDS_SET=1
    fi
  else
    uids=$(resolve_app_uids)
    if [ "${FW_IN_START:-0}" = "1" ]; then
      FW_APP_UIDS="$uids"
      FW_APP_UIDS_SET=1
    fi
  fi
  n=$(printf '%s\n' "$uids" | tr ',' '\n' | grep -cE '^[0-9]+$')
  if [ "$REAL_CMD" = "iptables" ]; then
    if [ -n "$uids" ]; then
      printf '%s\n' "$uids" > "$APP_UIDS_FILE"
    else
      : > "$APP_UIDS_FILE"
    fi
    n=$(app_uid_count)
  fi
  if [ "$n" = "0" ]; then
    log_msg "apps.list: no packages mapped to UIDs — app filter ($APP_MODE) is inactive"
    return 2
  fi

  # -m owner needs a socket, so UID matching runs in POSTROUTING; replies use the conn mark
  mark="$MARK_INCLUDE"
  [ "$APP_MODE" = "exclude" ] && mark="$MARK_EXCLUDE"
  $CMD -w -t mangle -N $IPT_GROUP_APP 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_APP
  # Not a `| while read` pipeline: in the batch path $CMD appends to
  # FW_BATCH_BUF, and a pipeline would run the loop in a subshell and lose
  # every --uid-owner rule on iptables-restore systems.
  # Collapse contiguous UIDs into ranges (e.g. 10001-10003) and output single UIDs.
  # Netfilter's xt_owner only accepts a single UID or range (from-to), never comma-separated lists.
  chunks=$(printf '%s\n' "$uids" | tr ',' '\n' | grep -E '^[0-9]+$' | sort -n -u | awk '
      {
        if (NR == 1) { s = p = $1; next }
        if ($1 == p + 1) { p = $1; next }
        print (s == p ? s : s "-" p)
        s = p = $1
      }
      END {
        if (NR > 0 && s != "") print (s == p ? s : s "-" p)
      }')
  for chunk in $chunks; do
    $CMD -w -t mangle -A $IPT_GROUP_APP -m owner --uid-owner "$chunk" -j CONNMARK --set-xmark "$mark"
  done
  $CMD -w -t mangle -A $IPT_GROUP_POST -j $IPT_GROUP_APP
  if [ "$APP_MODE" = "exclude" ]; then
    $CMD -w -t mangle -A $IPT_GROUP_POST -m connmark --mark "$MARK_EXCLUDE" -j RETURN
    $CMD -w -t mangle -A $IPT_GROUP_PRE -m connmark --mark "$MARK_EXCLUDE" -j RETURN
  else
    $CMD -w -t mangle -A $IPT_GROUP_POST -m connmark ! --mark "$MARK_INCLUDE" -j RETURN
    $CMD -w -t mangle -A $IPT_GROUP_PRE -m connmark ! --mark "$MARK_INCLUDE" -j RETURN
  fi
  log_msg "App filter ($APP_MODE): $n UIDs"
  return 0
}

# Calls bypass profile with Meta and Telegram networks interpolated
calls_args() {
  local m t
  m=$(printf '%s' "$META_NET4 $META_NET6" | tr ' ' ',')
  t=$(printf '%s' "$TG_NET4 $TG_NET6" | tr ' ' ',')
  norm_args "$(sed -e "s#@META@#$m#g" -e "s#@TG@#$t#g" "$MODDIR/defaults/calls-bypass.conf")"
}

# Add ports or ranges (a:b) to iptables list. Redundant entries covered by a
# new range are dropped (multiport max 15 ports; ranges count as 2).
port_list_add() { # <list> <port|a:b>...
  local l="$1"; shift
  printf '%s\n' "$@" | awk -v l="$l" '
    function lo(x) { return x ~ /:/ ? substr(x, 1, index(x, ":") - 1) + 0 : x + 0 }
    function hi(x) { return x ~ /:/ ? substr(x, index(x, ":") + 1) + 0 : x + 0 }
    BEGIN { n = split(l, a, ",") }
    NF { add[++m] = $0 }
    END {
      out = ""
      for (i = 1; i <= n; i++) {
        if (a[i] == "") continue
        cov = 0
        for (j = 1; j <= m; j++) if (a[i] != add[j] && lo(a[i]) >= lo(add[j]) && hi(a[i]) <= hi(add[j])) cov = 1
        if (!cov) out = out (out == "" ? "" : ",") a[i]
      }
      for (j = 1; j <= m; j++) {
        dup = 0
        for (i = 1; i <= n; i++) if (lo(add[j]) >= lo(a[i]) && hi(add[j]) <= hi(a[i])) dup = 1
        if (!dup) out = out (out == "" ? "" : ",") add[j]
      }
      printf "%s", out
    }'
}

port_list_without() {
  printf ',%s,' "$1" | sed "s/,$2,/,/g; s/^,//; s/,\$//"
}

dev_idle() { [ -f "$IDLE_FILE" ]; }

# Привычки владельца: когда телефон обычно засыпает надолго и просыпается
# (как это для своих задач копит Android). Пишет watchdog после сна дольше
# USAGE_LONG секунд: «sleep минута-суток» и «wake минута-суток», последние
# USAGE_KEEP каждого вида. По ним:
#   - ночное обучение: телефон спит, на зарядке, сейчас обычное время сна —
#     умный режим учится, как днём (без зарядки — нет: 6–8 часов сна съели бы
#     батарею), чтобы утром всё уже работало;
#   - подготовка к пробуждению: за полчаса до обычного пробуждения — частая
#     проверка DNS обхода геоблока, чтобы утром маршруты были свежими.
# Без данных (меньше USAGE_MIN снов) ночь — 01:00–06:00, подготовки нет
USAGE_FILE="$STATE_DIR/usage"
USAGE_LONG=10800
USAGE_KEEP=14
USAGE_MIN=3
NIGHT_FILE="$STATE_DIR/night_learn"   # есть — идёт ночное обучение
# минута суток сейчас (08 и 09 — не восьмеричные)
mod_now() {
  local h m
  h=$(date +%H 2>/dev/null)
  m=$(date +%M 2>/dev/null)
  case "$h" in ''|*[!0-9]*) h=0 ;; esac
  case "$m" in ''|*[!0-9]*) m=0 ;; esac
  echo $(( ${h#0} * 60 + ${m#0} ))
}
usage_add() { # <sleep|wake> <минута суток>
  local utmp="$USAGE_FILE.tmp.$$"
  mkdir -p "$STATE_DIR"
  if { cat "$USAGE_FILE" 2>/dev/null; echo "$1 $2"; } | awk -v k="$USAGE_KEEP" '
    { n[$1]++; l[$1, n[$1]] = $2 } END { for (t in n) for (i = (n[t] > k ? n[t] - k + 1 : 1); i <= n[t]; i++) print t, l[t, i] }' > "$utmp"; then
    mv -f "$utmp" "$USAGE_FILE" || rm -f "$utmp"
  else
    rm -f "$utmp"
  fi
}
# Обычное время: медиана, отсчитанная от полудня (сон около полуночи не
# рвётся на 23:50 и 00:10). -> минута суток | пусто, если данных мало
usage_pred() { # <sleep|wake>
  awk -v k="$1" -v min="$USAGE_MIN" '$1 == k { v[++n] = ($2 + 720) % 1440 }
    END { if (n < min) exit
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (v[j] < v[i]) { t = v[i]; v[i] = v[j]; v[j] = t }
      m = (n % 2) ? v[(n + 1) / 2] : int((v[n / 2] + v[n / 2 + 1]) / 2)
      print (m + 720) % 1440 }' "$USAGE_FILE" 2>/dev/null
}
# на зарядке (или полностью заряжен у зарядки)
on_charger() {
  local f
  for f in /sys/class/power_supply/battery/status /sys/class/power_supply/*/status; do
    [ -r "$f" ] || continue
    case "$(cat "$f" 2>/dev/null)" in Charging|Full) return 0 ;; esac
  done
  return 1
}
# экран включён — человек взял телефон (во время ночного обучения трафик —
# сам модуль, и пробуждение видно только так)
screen_on() { dumpsys power 2>/dev/null | grep -q 'mWakefulness=Awake'; }
# сейчас обычное время сна: от засыпания до получаса перед пробуждением
night_now() {
  local s w n
  s=$(usage_pred sleep); w=$(usage_pred wake)
  if [ -z "$s" ] || [ -z "$w" ]; then s=60; w=360; fi
  w=$(( (w - 30 + 1440) % 1440 )); n=$(mod_now)
  s=$(( (s + 720) % 1440 )); w=$(( (w + 720) % 1440 )); n=$(( (n + 720) % 1440 ))
  [ "$n" -ge "$s" ] && [ "$n" -lt "$w" ]
}
night_learn_ok() { dev_idle && on_charger && night_now; }

# Расстояние до фильтра (nfqws2-helper -ttltrace, замер — nfqws2-ctl
# dpi-distance): «сеть узлов-до-сервера узел-фильтра время». Вариант умного
# режима с фейком ip_ttl=2 берёт срок жизни по месту фильтра этой сети: такой
# фейк фильтр видит, а сервер — нет (2 — наугад: у одних фильтр ближе, у
# других дальше). Замер — раз в неделю для каждой сети
DPI_TTL_FILE="$STATE_DIR/dpi_ttl"
DPI_TTL_EVERY=604800
DPI_TTL_VARIANT="hostfakesplit:host=www.google.com:midhost=midsld-2:repeats=4:ip_ttl=2:ip6_ttl=2"
dpi_ttl() { # -> срок жизни фейка для текущей сети | пусто
  local net n h f t
  [ -s "$DPI_TTL_FILE" ] || return 0
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  read -r n h f t < "$DPI_TTL_FILE"
  if [ -z "$net" ] || [ "$n" != "$net" ]; then return 0; fi
  case "$h$f" in *[!0-9]*|'') return 0 ;; esac
  # фейк должен дойти до фильтра и не дойти до сервера
  if [ "$f" -ge 1 ] && [ "$h" -gt $((f + 1)) ]; then
    echo "$f"
  fi
}
dpi_ttl_due() {
  local net n t try now
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  case "$net" in ''|offline) return 1 ;; esac
  [ -x "$HELPER_BIN" ] || return 1
  # попытка не чаще раза в час (сеть могла не отвечать)
  try=$(cat "$DPI_TTL_FILE.try" 2>/dev/null)
  now=$(date +%s 2>/dev/null)
  : "${now:=0}"
  if [ -n "$try" ]; then
    if [ $(( now - try )) -lt 3600 ]; then return 1; fi
  fi
  [ -s "$DPI_TTL_FILE" ] || return 0
  read -r n _ _ t < "$DPI_TTL_FILE"
  if [ "$n" != "$net" ]; then return 0; fi
  if [ $(( now - ${t:-0} )) -ge "$DPI_TTL_EVERY" ]; then return 0; fi
  return 1
}
ttl_inject() {
  local t
  t=$(dpi_ttl)
  if [ -z "$t" ]; then
    cat
    return
  fi
  sed "s/$DPI_TTL_VARIANT/$(printf '%s' "$DPI_TTL_VARIANT" | sed "s/ip_ttl=2:ip6_ttl=2/ip_ttl=$t:ip6_ttl=$t/")/"
}
# Принято и отдано всеми интерфейсами, кроме lo и служебных, — в КБ (в КБ —
# потому что арифметика mksh 32-битная, а счётчики байт её переполняют)
net_kbytes() {
  awk 'NR > 2 { sub(/^ */, ""); i = index($0, ":"); n = substr($0, 1, i - 1); if (n == "lo" || n ~ /^(dummy|ifb)/) next
    split(substr($0, i + 1), f, " "); s += f[1] + f[9] } END { printf "%d\n", s / 1024 }' /proc/net/dev 2>/dev/null
}

stat_inject() {
  if [ "${NFQWS_NO_STAT:-0}" = "1" ]; then
    cat
    return 0
  fi
  local name
  name="${STAT_NAME:-$(head -n 1 "$ACTIVE_FILE" 2>/dev/null | tr -d '\r\n')}"
  name=$(printf '%s' "${name:-default}" | sed 's/[^A-Za-z0-9_.-]/_/g')
  awk -v name="${name:-default}" -v home="$CONFDIR" -v lua="$LUA_DIR" '
    function flush(   i, tcp, lua_any, at, is_smart) {
      tcp = 0; lua_any = 0; at = 0; is_smart = 0
      for (i = 1; i <= n; i++) {
        if (p[i] ~ /^--filter-tcp=/) tcp = 1
        if (p[i] ~ /^--lua-desync=/) {
          lua_any = 1
          if (p[i] ~ /^--lua-desync=smart(:|$)/) is_smart = 1
        }
        if (!at && p[i] ~ /^--(in-range|out-range|payload|lua-desync)=/) at = i
      }
      for (i = 1; i <= n; i++) {
        if (tcp && lua_any && !is_smart && i == at)
          out = out " --in-range=-s19000 --out-range=-s34228 --payload=all --lua-desync=smartstat:home=" home ":name=" name " --in-range=x --out-range=a --payload=all"
        out = out " " p[i]
        if (p[i] ~ /^--lua-init=/) { lastinit = length(out); if (p[i] ~ /zapret-auto\.lua$/) hasauto = 1; if (p[i] ~ /zapret-smart\.lua$/) hassmart = 1; if (p[i] ~ /zapret-lib\.lua$/) haslib = 1 }
      }
      n = 0
    }
    { for (j = 1; j <= NF; j++) { if ($j == "--new") { flush(); out = out " --new" } else p[++n] = $j } }
    END {
      flush()
      if (!haslib || !lastinit) { print substr(original, 2); exit }
      add = ""
      if (!hasauto) add = add " --lua-init=@" lua "/zapret-auto.lua"
      if (!hassmart) add = add " --lua-init=@" lua "/zapret-smart.lua"
      out = substr(out, 1, lastinit) add substr(out, lastinit + 1)
      print substr(out, 2)
    }
    { original = original " " $0 }
  '
}

# One list twice in the same nfqws2 profile (between --new) is rejected:
# "failed to register hostlist". Menu-style MODE_AUTO repeats the exclusions
# from MODE_LIST, and imported configs can add a list that is already there.
# Drop the repeats; the next profile may list the same files again.
lists_dedup() {
  awk '{
    out = ""
    for (i = 1; i <= NF; i++) {
      t = $i
      if (t == "--new") { split("", seen) }
      else if (t ~ /^--(hostlist|hostlist-exclude|hostlist-auto|ipset|ipset-exclude)=/) {
        if (t in seen) continue
        seen[t] = 1
      }
      out = out (out == "" ? "" : " ") t
    }
    printf "%s%s", (NR > 1 ? "\n" : ""), out
  }'
}

_startup_args() {
  local base tcp quic udp extra custom ipset
  base=$(norm_args "$NFQWS_BASE_ARGS")
  tcp=$(norm_args "$NFQWS_ARGS")
  quic=$(norm_args "$NFQWS_ARGS_QUIC")
  udp=$(norm_args "$NFQWS_ARGS_UDP")
  extra=$(norm_args "$NFQWS_EXTRA_ARGS")
  custom=$(norm_args "$NFQWS_ARGS_CUSTOM")
  ipset=""
  if [ -n "$NFQWS_ARGS_IPSET" ] && [ "$(list_count "$LISTS_DIR/ipset.list")" -gt 0 ]; then
    ipset=$(norm_args "$NFQWS_ARGS_IPSET")
  fi

  local args="--user=$NFQWS_USER --qnum=$NFQUEUE_NUM"

  if [ -n "$ISP_INTERFACE" ] && [ "$(echo $ISP_INTERFACE | wc -w)" -gt 1 ]; then
    args="$args --bind-fix4"
    [ "$IPV6_ENABLED" != "0" ] && args="$args --bind-fix6"
  fi

  if [ "$LOG_LEVEL" = "1" ]; then
    args="--debug=@$LOG_DIR/nfqws2-debug.log $args"
  else
    args="--debug=@$NFQWS_LOG $args"
  fi

  args="$args $base"
  # Calls bypass profile placed before main strategy
  if [ "$CALLS_BYPASS" = "1" ] && [ -f "$MODDIR/defaults/calls-bypass.conf" ]; then
    args="$args --blob=calls_stun:@$BLOBS_DIR/stun.bin --blob=calls_tls:@$BLOBS_DIR/tls_clienthello.bin $(calls_args) --new"
  fi
  [ -n "$custom" ] && args="$args $custom --new"
  [ -n "$udp" ] && args="$args $udp --new"

  local ipset_ex=""
  if [ -n "$ipset" ] && [ -f "$LISTS_DIR/exclude.list" ]; then
    ipset_ex="--hostlist-exclude=$LISTS_DIR/exclude.list"
  fi

  if [ -n "$quic" ] && [ "$BLOCK_QUIC" != "1" ]; then
    [ -n "$ipset" ] && args="$args $quic $ipset $ipset_ex --ipset-ip=0.0.0.0 --new"
    args="$args $quic $extra --new"
  fi

  [ -n "$ipset" ] && args="$args $tcp $ipset $ipset_ex --ipset-ip=0.0.0.0 --new"
  args="$args $tcp $extra"

  printf '%s' "$args" | tr -s ' ' | lists_dedup | stat_inject | ttl_inject
}

dry_run_check() { # <args...>
  [ -x "$NFQWS_BIN" ] || return 0
  local out rc
  out=$(
    cd "$MODDIR/bin" 2>/dev/null || exit 1
    set -f
    if [ "$#" -eq 1 ]; then
      set -- $1
    fi
    "$NFQWS_BIN" --dry-run "$@" 2>&1
  )
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
    else
      echo "nfqws2: parameter error (code $rc)"
    fi
    return "$rc"
  fi
  return 0
}

validate_conf_file() { # <conf_file> [args_out_file]
  local f="$1" args_out="${2:-}" err out rc
  [ -f "$f" ] || { echo "Файл не найден: $f"; return 1; }
  err=$(validate_conf "$f" 2>&1) || { echo "$err"; return 1; }
  err=$(conf_trusted_paths_ok "$f" 2>&1) || {
    echo "$(M 'Путь вне модуля в параметрах nfqws2:' 'Path outside the module in nfqws2 arguments:') $err"
    return 1
  }
  err=$(validate_strategy_blob_references "$f" 2>&1) || { echo "$err"; return 1; }
  out=$(
    export CONFDIR MODDIR
    . "$f" >/dev/null 2>&1 || { echo "Ошибка синтаксиса в $f"; exit 1; }
    set_defaults
    err=$(validate_args_conf) || { echo "$err"; exit 1; }
    local args
    args=$(_startup_args)
    dry_run_check "$args" || exit 1
    if [ -n "$args_out" ]; then
      printf '%s\n' "$args" > "$args_out" 2>/dev/null || true
    fi
  )
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
    else
      echo "Ошибка валидации параметров nfqws2 (код $rc)"
    fi
    return "$rc"
  fi
  return 0
}

get_strategy_packet_limits() { # [conffile]
  local f="${1:-$CONFFILE}"
  local t_out="" t_in="" u_out="" u_in=""
  if [ -f "$f" ]; then
    set -- $(awk '
      /^[#[:space:]]*NFQWS2_TCP_PKT_OUT=/ && to == "" { v = $0; sub(/.*=/, "", v); gsub(/[^0-9]/, "", v); to = v }
      /^[#[:space:]]*NFQWS2_TCP_PKT_IN=/  && ti == "" { v = $0; sub(/.*=/, "", v); gsub(/[^0-9]/, "", v); ti = v }
      /^[#[:space:]]*NFQWS2_UDP_PKT_OUT=/ && uo == "" { v = $0; sub(/.*=/, "", v); gsub(/[^0-9]/, "", v); uo = v }
      /^[#[:space:]]*NFQWS2_UDP_PKT_IN=/  && ui == "" { v = $0; sub(/.*=/, "", v); gsub(/[^0-9]/, "", v); ui = v }
      END { printf "%s %s %s %s\n", (to == "" ? "-" : to), (ti == "" ? "-" : ti), (uo == "" ? "-" : uo), (ui == "" ? "-" : ui) }
    ' "$f" 2>/dev/null)
    [ "${1:-}" != "-" ] && t_out="$1"
    [ "${2:-}" != "-" ] && t_in="$2"
    [ "${3:-}" != "-" ] && u_out="$3"
    [ "${4:-}" != "-" ] && u_in="$4"
  fi
  printf '%s %s %s %s' "${t_out:-$PKT_LIMIT_OUT}" "${t_in:-$PKT_LIMIT_IN}" "${u_out:-$PKT_LIMIT_OUT}" "${u_in:-$PKT_LIMIT_IN}"
}

collect_capture_ports() { # <proto: tcp|udp> [args_string]
  local proto="${1:-tcp}" args="${2:-}"
  if [ -z "$args" ]; then
    args="$NFQWS_ARGS $NFQWS_ARGS_QUIC $NFQWS_ARGS_UDP $NFQWS_ARGS_CUSTOM"
  fi
  printf '%s\n' "$args" | awk -v proto="$proto" '
    BEGIN { pat = "--filter-" proto "=" }
    {
      s = $0
      while (match(s, /--filter-(tcp|udp)=[^ "\t]+/)) {
        tok = substr(s, RSTART, RLENGTH)
        s = substr(s, RSTART + RLENGTH)
        if (substr(tok, 1, length(pat)) == pat) {
          val = substr(tok, length(pat) + 1)
          n = split(val, arr, ",")
          for (i = 1; i <= n; i++) {
            p = arr[i]
            gsub(/-/, ":", p)
            if (p != "") {
              split(p, sp, ":")
              order[p] = sp[1] + 0
              seen[p] = 1
            }
          }
        }
      }
    }
    END {
      cnt = 0
      for (p in seen) items[++cnt] = p
      for (i = 1; i <= cnt; i++) {
        for (j = i + 1; j <= cnt; j++) {
          if (order[items[i]] > order[items[j]]) {
            tmp = items[i]; items[i] = items[j]; items[j] = tmp
          }
        }
      }
      res = ""
      for (i = 1; i <= cnt; i++) res = (res == "" ? items[i] : res "," items[i])
      print res
    }'
}

heal_blob() { # <blob_path> -> 0 if healed/exists, 1 if not healable
  local target="$1"
  [ -f "$target" ] && return 0
  local base="${target##*/}" dir="${target%/*}"
  [ -n "$dir" ] && mkdir -p "$dir" 2>/dev/null

  # 1. Try to restore from $MODDIR/blobs/ if target is in another directory
  if [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/$base" ]; then
    cp -f "$MODDIR/blobs/$base" "$target" 2>/dev/null && return 0
  fi

  # 2. Try to restore from $MODDIR/lua/ if target is in another directory
  if [ -n "$MODDIR" ] && [ -f "$MODDIR/lua/$base" ]; then
    cp -f "$MODDIR/lua/$base" "$target" 2>/dev/null && return 0
  fi

  # 3. Heal known standard zero blobs
  case "$base" in
    zero_256.bin)
      dd if=/dev/zero of="$target" bs=256 count=1 >/dev/null 2>&1 && return 0
      ;;
    zero_512.bin)
      dd if=/dev/zero of="$target" bs=512 count=1 >/dev/null 2>&1 && return 0
      ;;
    zero_1024.bin)
      dd if=/dev/zero of="$target" bs=1024 count=1 >/dev/null 2>&1 && return 0
      ;;
    quic_initial.bin|quic_initial_www_google_com.bin)
      if [ -f "$dir/quic_initial.bin" ]; then
        cp -f "$dir/quic_initial.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/quic_initial.bin" ]; then
        cp -f "$MODDIR/blobs/quic_initial.bin" "$target" 2>/dev/null && return 0
      elif [ -f "$dir/quic_initial_www_google_com.bin" ]; then
        cp -f "$dir/quic_initial_www_google_com.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/quic_initial_www_google_com.bin" ]; then
        cp -f "$MODDIR/blobs/quic_initial_www_google_com.bin" "$target" 2>/dev/null && return 0
      fi
      ;;
    tls_clienthello.bin|tls_clienthello_www_google_com.bin)
      if [ -f "$dir/tls_clienthello.bin" ]; then
        cp -f "$dir/tls_clienthello.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/tls_clienthello.bin" ]; then
        cp -f "$MODDIR/blobs/tls_clienthello.bin" "$target" 2>/dev/null && return 0
      elif [ -f "$dir/tls_clienthello_www_google_com.bin" ]; then
        cp -f "$dir/tls_clienthello_www_google_com.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/tls_clienthello_www_google_com.bin" ]; then
        cp -f "$MODDIR/blobs/tls_clienthello_www_google_com.bin" "$target" 2>/dev/null && return 0
      fi
      ;;
    quic_initial_steamcommunity_com.bin|ACTIVE_DISCORD_UDP.bin|discord_udp.bin)
      if [ -f "$dir/quic_initial_steamcommunity_com.bin" ]; then
        cp -f "$dir/quic_initial_steamcommunity_com.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/quic_initial_steamcommunity_com.bin" ]; then
        cp -f "$MODDIR/blobs/quic_initial_steamcommunity_com.bin" "$target" 2>/dev/null && return 0
      elif [ -f "$dir/ACTIVE_DISCORD_UDP.bin" ]; then
        cp -f "$dir/ACTIVE_DISCORD_UDP.bin" "$target" 2>/dev/null && return 0
      elif [ -n "$MODDIR" ] && [ -f "$MODDIR/blobs/ACTIVE_DISCORD_UDP.bin" ]; then
        cp -f "$MODDIR/blobs/ACTIVE_DISCORD_UDP.bin" "$target" 2>/dev/null && return 0
      fi
      ;;
  esac
  return 1
}

_extract_at_paths() { # [skip_comments=1] -> expanded unique @file paths on stdout
  awk -v skip_comments="${1:-1}" -v lua="$LUA_DIR" -v blobs="$BLOBS_DIR" -v conf="$CONFDIR" -v mod="$MODDIR" '
    function sub_tok(s, k, v,   i) {
      while ((i = index(s, k)) > 0) s = substr(s, 1, i - 1) v substr(s, i + length(k))
      return s
    }
    {
      s = $0
      if (skip_comments && s ~ /^[[:space:]]*#/) next
      while (match(s, /@[-A-Za-z0-9_.\/${}]+/)) {
        p = substr(s, RSTART + 1, RLENGTH - 1)
        s = substr(s, RSTART + RLENGTH)
        if (p ~ /^(META|TG)/) continue
        p = sub_tok(p, "${LUA_DIR}", lua)
        p = sub_tok(p, "$LUA_DIR", lua)
        p = sub_tok(p, "${BLOBS_DIR}", blobs)
        p = sub_tok(p, "$BLOBS_DIR", blobs)
        p = sub_tok(p, "${CONFDIR}", conf)
        p = sub_tok(p, "$CONFDIR", conf)
        p = sub_tok(p, "${MODDIR}", mod)
        p = sub_tok(p, "$MODDIR", mod)
        if (p ~ /\/(nfqws2-debug\.log|nfqws2\.log|auto\.log)$/) continue
        if (!seen[p]++) print p
      }
    }'
}

validate_strategy_blob_references() { # <args_or_conffile>
  local content="$1" f missing=0 refs old_ifs
  if [ -f "$content" ]; then
    content=$(cat "$content" 2>/dev/null)
  fi

  refs=$(printf '%s\n' "$content" | _extract_at_paths 1)
  old_ifs="$IFS"
  IFS='
'
  for f in $refs; do
    IFS="$old_ifs"
    # A config may only load scripts/blobs shipped with the module (MODDIR) or
    # placed by root (CONFDIR). Anything else — /sdcard, /data/local/tmp — would
    # let an imported file make nfqws2 execute attacker-supplied Lua as root.
    case "$f" in
      "$MODDIR"/*|"$CONFDIR"/*) ;;
      *)
        echo "Error: @ reference outside the module is not allowed: $f"
        missing=$((missing + 1))
        continue
        ;;
    esac
    case "$f" in
      */../*|*/..|*/./*|*/.)
        echo "Error: @ reference with relative segments is not allowed: $f"
        missing=$((missing + 1))
        continue
        ;;
    esac
    if [ ! -f "$f" ]; then
      heal_blob "$f" 2>/dev/null || true
    fi
    if [ ! -f "$f" ]; then
      echo "Error: blob or script file not found: $f"
      missing=$((missing + 1))
    fi
  done
  IFS="$old_ifs"
  [ "$missing" -eq 0 ] || return 1
  return 0
}

save_working_snapshot() { # [conffile]
  local conf="${1:-$CONFFILE}"
  mkdir -p "$SNAPSHOT_DIR" 2>/dev/null
  if [ -f "$conf" ]; then
    cp -f "$conf" "$SNAPSHOT_DIR/nfqws2.conf" 2>/dev/null || true
  fi
  if [ -f "$ACTIVE_FILE" ]; then
    cp -f "$ACTIVE_FILE" "$SNAPSHOT_DIR/active" 2>/dev/null || true
  fi
  date +%s > "$SNAPSHOT_DIR/saved_at" 2>/dev/null || true
}

rollback_to_snapshot() {
  if [ ! -f "$SNAPSHOT_DIR/nfqws2.conf" ]; then
    echo "Нет сохранённого рабочего снимка для отката" >&2
    return 1
  fi
  cp -f "$SNAPSHOT_DIR/nfqws2.conf" "$CONFFILE" 2>/dev/null || return 1
  if [ -f "$SNAPSHOT_DIR/active" ]; then
    cp -f "$SNAPSHOT_DIR/active" "$ACTIVE_FILE" 2>/dev/null || true
  fi
  rm -f "$STATE_DIR/rollback_armed" 2>/dev/null || true
  return 0
}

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



kernel_modules() {
  command -v modprobe >/dev/null 2>&1 || return 0
  modprobe -a -q nfnetlink_queue xt_multiport xt_connbytes xt_NFQUEUE xt_CONNMARK xt_connmark xt_owner nf_conntrack 2>/dev/null
  return 0
}

has_ipt_feature() {
  # Availability of an xtables match/target is a property of the kernel and the
  # iptables binaries, so the verdict is memoized per rule spec: probing costs
  # five iptables processes (~150 ms), and every firewall rebuild asks the same
  # questions on start and on each network change.
  local CMD="$1"
  shift
  local real="${FW_PROBE_CMD:-$CMD}"
  local key="f:$*" err rc
  if _ipt_cap_lookup "$real" "$key"; then
    case "$IPT_CAP_VALUE" in
      1) return 0 ;;
      0) return 1 ;;
    esac
  fi
  err=$(ipt_probe "$CMD" "$@" 2>&1)
  rc=$?
  case "$err" in
    # a locked, busy xtables, or missing binary is not a capability verdict: probe again next time
    *xtables*|*lock*|*'temporarily unavailable'*|*'not found'*|*'No such file'*) return "$rc" ;;
  esac
  if [ "$rc" -eq 0 ]; then
    _ipt_cap_cache_put "$real" "$key" 1
    return 0
  fi
  _ipt_cap_cache_put "$real" "$key" 0
  return 1
}

has_ip() {
  if [ -n "$MOCK_DIR" ]; then
    local mb="${MOCKBIN:-${MOCK_DIR%/mock}/bin}"
    if [ -n "$mb" ] && [ -x "$mb/ip" ]; then
      return 0
    fi
    return 1
  fi
  command -v ip >/dev/null 2>&1
}

# Kernel release + module versionCode, asked at most once per shell.
IPT_CAP_KERNEL=""
_ipt_cap_kernel() {
  if [ -z "$IPT_CAP_KERNEL" ]; then
    local kern vc
    kern=$(uname -r 2>/dev/null)
    vc=$(sed -n 's/^versionCode=//p' "$MODDIR/module.prop" 2>/dev/null | head -n1 | tr -d '\r\n')
    [ -n "$kern" ] && IPT_CAP_KERNEL="${kern}${vc:+:$vc}"
  fi
  [ -n "$IPT_CAP_KERNEL" ]
}

# Capability lookup without command substitution: sets IPT_CAP_VALUE.
_ipt_cap_lookup() { # <command> <probe key>
  IPT_CAP_VALUE=""
  [ -n "$MOCK_IPT_FEATURES" ] && return 1
  _ipt_cap_kernel || return 1
  [ -f "$IPT_CAP_CACHE" ] || return 1
  local k c p v
  while IFS='|' read -r k c p v; do
    if [ "$k" = "$IPT_CAP_KERNEL" ] && [ "$c" = "$1" ] && [ "$p" = "$2" ]; then
      IPT_CAP_VALUE="$v"
      return 0
    fi
  done < "$IPT_CAP_CACHE"
  return 1
}

_ipt_cap_cache_put() { # <command> <probe key> <value>
  [ -n "$MOCK_IPT_FEATURES" ] && return 0
  local kernel tmp lock w=0
  _ipt_cap_kernel || return 0
  kernel="$IPT_CAP_KERNEL"
  mkdir -p "$STATE_DIR" 2>/dev/null
  lock="$STATE_DIR/.cap_cache.lock"
  [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ] && rmdir "$lock" 2>/dev/null
  while ! mkdir "$lock" 2>/dev/null; do
    w=$((w + 1))
    [ "$w" -ge 10 ] && return 0
    sleep 0.05 2>/dev/null || sleep 1
  done
  tmp="$IPT_CAP_CACHE.tmp.$$"
  if [ -f "$IPT_CAP_CACHE" ]; then
    while IFS='|' read -r k c p v; do
      [ "$k" = "$kernel" ] && [ "$c" = "$1" ] && [ "$p" = "$2" ] && continue
      printf '%s|%s|%s|%s\n' "$k" "$c" "$p" "$v"
    done < "$IPT_CAP_CACHE" > "$tmp"
  fi
  printf '%s|%s|%s|%s\n' "$kernel" "$1" "$2" "$3" >> "$tmp"
  if ! mv -f "$tmp" "$IPT_CAP_CACHE"; then
    rm -f "$tmp"
  fi
  rmdir "$lock" 2>/dev/null || true
}

ipt_probe() {
  local CMD="$1"; shift
  local ch="nfqws_test_$$" err="" rc=1 attempt=1
  $CMD -w -t mangle -N "$ch" >/dev/null 2>&1
  $CMD -w -t mangle -F "$ch" >/dev/null 2>&1
  while [ "$attempt" -le 3 ]; do
    err=$($CMD -w -t mangle -A "$ch" "$@" 2>&1); rc=$?
    [ "$rc" -eq 0 ] && break
    case "$err" in
      *xtables*|*lock*|*'temporarily unavailable'*)
        sleep 0.1 2>/dev/null || sleep 1
        attempt=$((attempt + 1))
        ;;
      *) break ;;
    esac
  done
  $CMD -w -t mangle -F "$ch" >/dev/null 2>&1
  $CMD -w -t mangle -X "$ch" >/dev/null 2>&1
  [ "$rc" -eq 0 ] || printf '%s' "$err" | tail -n1
  return $rc
}

_ipt_set_wait_flag() { # <cmd> -> sets IPT_WAIT_CHECKED & IPT_WAIT_FLAG in current shell
  local cmd="${1:-iptables}"
  if [ -n "$IPT_WAIT_CHECKED" ]; then
    return 0
  fi
  IPT_WAIT_CHECKED=1
  IPT_WAIT_FLAG=""
  if _ipt_cap_lookup "$cmd" "wait_flag"; then
    if [ "$IPT_CAP_VALUE" != "none" ]; then
      IPT_WAIT_FLAG="$IPT_CAP_VALUE"
    fi
    return 0
  fi
  if "$cmd" -w 1 -L -n >/dev/null 2>&1; then
    IPT_WAIT_FLAG="-w"
    _ipt_cap_cache_put "$cmd" "wait_flag" "-w"
  elif "$cmd" -w -L -n >/dev/null 2>&1; then
    IPT_WAIT_FLAG="-w"
    _ipt_cap_cache_put "$cmd" "wait_flag" "-w"
  elif "$cmd" -L -n >/dev/null 2>&1; then
    _ipt_cap_cache_put "$cmd" "wait_flag" "none"
  fi
}

_ipt_lock_retry() { # <stdin_file_or_empty> <cmd> [args...]
  local stdin_f="$1"; shift
  local attempt=1 max_attempts=5 delay=0.1
  local err rc

  while [ "$attempt" -le "$max_attempts" ]; do
    if [ -n "$stdin_f" ]; then
      err=$("$@" < "$stdin_f" 2>&1)
      rc=$?
    else
      err=$("$@" 2>&1)
      rc=$?
    fi

    if [ "$rc" -eq 0 ]; then
      return 0
    fi

    case "$err" in
      *xtables*|*lock*|*temporarily\ unavailable*)
        sleep "$delay"
        case "$attempt" in
          1) delay=0.15 ;;
          2) delay=0.20 ;;
          3) delay=0.25 ;;
          4) delay=0.30 ;;
        esac
        attempt=$((attempt + 1))
        continue
        ;;
    esac

    break
  done

  if [ -n "$err" ]; then
    printf '%s\n' "$err" >&2
  fi
  return "$rc"
}

ipt_exec() { # <cmd> <args...>
  local cmd="$1"; shift
  if [ "$cmd" = "_fw_batch_cmd" ]; then
    _fw_batch_cmd "$@"
    return $?
  fi
  case "$1" in
    -w) shift ;;
  esac
  _ipt_set_wait_flag "$cmd"
  if [ -n "$IPT_WAIT_FLAG" ]; then
    _ipt_lock_retry "" "$cmd" "$IPT_WAIT_FLAG" "$@"
  else
    _ipt_lock_retry "" "$cmd" "$@"
  fi
}

ipt_restore_exec() { # <cmd: iptables|ip6tables> <rules_file>
  local cmd="$1" rules="$2"
  local restore_bin="${cmd}-restore"
  command -v "$restore_bin" >/dev/null 2>&1 || return 1

  local wait_arg="" checked_var="IPT_RESTORE_WAIT_CHECKED_v4" val_var="IPT_RESTORE_WAIT_v4"
  if [ "$cmd" = "ip6tables" ]; then
    checked_var="IPT_RESTORE_WAIT_CHECKED_v6"
    val_var="IPT_RESTORE_WAIT_v6"
  fi
  eval "wait_arg=\${$val_var:-}"
  if eval "[ -z \"\${$checked_var:-}\" ]"; then
    eval "$checked_var=1"
    wait_arg=""
    if _ipt_cap_lookup "$restore_bin" "wait_arg"; then
      if [ "$IPT_CAP_VALUE" != "none" ]; then
        wait_arg="$IPT_CAP_VALUE"
      fi
    elif "$restore_bin" -w 1 < /dev/null >/dev/null 2>&1; then
      wait_arg="-w 5"
      _ipt_cap_cache_put "$restore_bin" "wait_arg" "-w 5"
    elif "$restore_bin" -w < /dev/null >/dev/null 2>&1; then
      wait_arg="-w"
      _ipt_cap_cache_put "$restore_bin" "wait_arg" "-w"
    elif "$restore_bin" < /dev/null >/dev/null 2>&1; then
      _ipt_cap_cache_put "$restore_bin" "wait_arg" "none"
    fi
    eval "$val_var=\"\$wait_arg\""
  fi

  if [ -n "$wait_arg" ]; then
    _ipt_lock_retry "$rules" "$restore_bin" $wait_arg --noflush
  else
    _ipt_lock_retry "$rules" "$restore_bin" --noflush
  fi
}

detect_limiter() {
  local C="${1:-iptables}"
  if has_ipt_feature "$C" -m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:15 -j RETURN; then
    printf 'connbytes\n'
  else
    printf 'connmark_out\n'
  fi
}

_fw_chain_reset() { # <cmd> <table> <chain> <hook_chain> — empty our chain and unlink it from the hook
  local CMD="$1" TBL="$2" CH="$3" HOOK="$4"
  $CMD -w -t "$TBL" -N "$CH" 2>/dev/null
  $CMD -w -t "$TBL" -F "$CH"
  while $CMD -w -t "$TBL" -D "$HOOK" -j "$CH" 2>/dev/null; do :; done
}

_fw_chain_remove() { # <cmd> <table> <chain> <hook_chain...> — drop a chain left by an earlier run
  local CMD="$1" TBL="$2" CH="$3" HOOK
  shift 3
  "$CMD" -w -t "$TBL" -S "$CH" >/dev/null 2>&1 || return 0
  for HOOK in "$@"; do
    while "$CMD" -w -t "$TBL" -D "$HOOK" -j "$CH" 2>/dev/null; do :; done
  done
  "$CMD" -w -t "$TBL" -F "$CH" 2>/dev/null
  "$CMD" -w -t "$TBL" -X "$CH" 2>/dev/null
  return 0
}

_fw_counter_chain() {
  local CMD="$1" CH="$2" MASK="$3" STEP="$4" LIM="$5" k
  case "$LIM" in ''|*[!0-9]*) LIM=15 ;; esac
  [ "$LIM" -gt 15 ] && LIM=15
  [ "$LIM" -lt 1 ] && LIM=1
  $CMD -w -t mangle -N "$CH" 2>/dev/null
  $CMD -w -t mangle -F "$CH"
  $CMD -w -t mangle -A "$CH" -m connmark --mark $((LIM * STEP))/$MASK -j RETURN
  k=$((LIM - 1))
  while [ "$k" -ge 0 ]; do
    $CMD -w -t mangle -A "$CH" -m connmark --mark $((k * STEP))/$MASK -j CONNMARK --set-xmark $(((k + 1) * STEP))/$MASK
    k=$((k - 1))
  done
  $CMD -w -t mangle -A "$CH" -j NFQUEUE --queue-num $NFQUEUE_NUM --queue-bypass
}

_fw_multiport_chunks() { # <comma_ports> -> space-separated <=15-slot chunks
  printf '%s' "$1" | awk -F, '
    {
      chunk = ""; slots = 0
      for (i = 1; i <= NF; i++) {
        p = $i
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
        if (p == "") continue
        cost = (p ~ /[:\-]/) ? 2 : 1
        if (slots > 0 && slots + cost > 15) {
          printf "%s ", chunk
          chunk = p
          slots = cost
        } else {
          chunk = (chunk == "" ? p : chunk "," p)
          slots += cost
        }
      }
      if (chunk != "") printf "%s", chunk
    }'
}

_fw_add_rule() {
  # $1: CMD, $2: CHAIN, $3: IFSPEC (-o / -i), $4: proto (tcp/udp), $5: dir (dports/sports), $6: ports, $7: extra flags, $8: target
  local CMD="$1" CH="$2" IFSPEC="$3" PROTO="$4" DIR="$5" PORTS="$6" EXTRA="$7" TARGET="$8"
  [ -z "$PORTS" ] && return 0

  local applied=0 chunk chunks=""
  if [ "$HAS_MULTIPORT" = "1" ]; then
    applied=1
    chunks=$(_fw_multiport_chunks "$PORTS")
    for chunk in $chunks; do
      if ! $CMD -w -t mangle -A "$CH" $IFSPEC -p "$PROTO" -m multiport "--$DIR" "$chunk" $EXTRA $TARGET 2>/dev/null; then
        applied=0
        break
      fi
    done
  fi

  if [ "$applied" = "0" ]; then
    local sdir p
    if [ "$DIR" = "dports" ]; then
      sdir="--dport"
    else
      sdir="--sport"
    fi
    for p in $(printf '%s' "$PORTS" | tr ',' ' '); do
      $CMD -w -t mangle -A "$CH" $IFSPEC -p "$PROTO" $sdir "$p" $EXTRA $TARGET 2>/dev/null
    done
  fi
}

_fw_batch_cmd() {
  local table=mangle original="$*"
  case "$original" in
    *nfqws_test*)
      # run via real command to reflect actual kernel
      "$FW_PROBE_CMD" $original; return $? ;;
  esac
  [ "$1" = "-w" ] && shift
  if [ "$1" = "-t" ]; then table="$2"; shift 2; fi
  case "$1" in
    -D) return 1 ;;
    -I)
      case "$2" in
        POSTROUTING|PREROUTING|FORWARD) return 0 ;;
        *)
          FW_BATCH_BUF="$FW_BATCH_BUF$table|$*
"
          return 0 ;;
      esac
      ;;
    -N|-F|-X|-A)
      FW_BATCH_BUF="$FW_BATCH_BUF$table|$*
"
      return 0 ;;
  esac
  return 1
}

_fw_hook_exec() {
  local use_exec="$1"
  shift
  if [ "$use_exec" = "1" ]; then
    ipt_exec "$@"
  else
    local cmd="$1"
    shift
    "$cmd" -w "$@"
  fi
}

# Shared awk prologue for the two rule gatherers below: nft/legacy print the
# same mark value with different leading zeros (0x00100000 vs 0x100000), so
# both halves are compared as normalized text.
_AWK_IPT_FUNCS='
function nx(s,   p, a, b) {
  p = index(s, "/")
  if (p > 0) { a = substr(s, 1, p - 1); b = substr(s, p + 1) } else { a = s; b = "" }
  sub(/^0x/, "", a); while (length(a) > 1 && substr(a, 1, 1) == "0") a = substr(a, 2)
  if (b != "") {
    sub(/^0x/, "", b); while (length(b) > 1 && substr(b, 1, 1) == "0") b = substr(b, 2)
    return a "/" b
  }
  return a
}
function nx_eq(raw, ref) {
  if (index(ref, "/") > 0 && index(raw, "/") == 0) return nx(raw) == nx(substr(ref, 1, index(ref, "/") - 1))
  return nx(raw) == nx(ref)
}
function get_flag(line, pat,   idx, rest) {
  idx = index(line, pat)
  if (idx == 0) return ""
  rest = substr(line, idx + length(pat))
  sub(/[[:space:]].*$/, "", rest)
  return rest
}
'

_fw_hook_main_chains_batch() { # <cmd: iptables|ip6tables>
  local CMD="$1" save_out hook_in hook_tmp rc=0 base_dir
  command -v "$CMD-save" >/dev/null 2>&1 || return 1
  command -v "$CMD-restore" >/dev/null 2>&1 || return 1
  save_out=$("$CMD-save" 2>/dev/null) || return 1
  [ -n "$save_out" ] || return 1
  hook_in=$(printf '%s\n' "$save_out" | awk \
    -v cmd="$CMD" \
    -v post="$IPT_GROUP_POST" -v pre="$IPT_GROUP_PRE" -v fwd="$IPT_GROUP_FWD" -v natc="$IPT_GROUP_NAT" \
    -v bout="$BENCH_CHAIN_OUT" -v bin="$BENCH_CHAIN_IN" \
    -v hotspot="$ENABLE_HOTSPOT" -v natfix="$NAT_FIX" -v ttlicmp="$FILTER_TTL_ICMP" \
    -v mp="$MARK_PROCESSED" -v mrenat="$MARK_RENAT" -v mttl="$MARK_TTL_ICMP" "$_AWK_IPT_FUNCS"'
    BEGIN { post_pos = 1; pre_pos = 1 }
    /^\*/ { t = substr($0, 2); next }
    t == "mangle" && /^-A / {
      ch = $2
      if (ch == "POSTROUTING") {
        if ($0 ~ ("-j " post "([[:space:]]|$)")) {
          r = $0; sub(/^-A /, "-D ", r); m_del[++mdn] = r; next
        }
        mk = get_flag($0, "-m mark --mark ")
        xm = get_flag($0, "--set-xmark ")
        if (mk != "" && xm != "" && nx_eq(mk, mp)) {
          if (nx_eq(xm, "0x0/0x40000000") || nx_eq(xm, mrenat) || nx_eq(xm, mttl)) {
            r = $0; sub(/^-A /, "-D ", r); m_del[++mdn] = r; next
          }
        }
        if ($0 ~ ("-j " bout "([[:space:]]|$)")) post_pos = 2
      } else if (ch == "PREROUTING") {
        if ($0 ~ ("-j " pre "([[:space:]]|$)")) {
          r = $0; sub(/^-A /, "-D ", r); m_del[++mdn] = r; next
        }
        if ($0 ~ ("-j " bin "([[:space:]]|$)")) pre_pos = 2
      } else if (ch == "FORWARD" && hotspot == "1") {
        if ($0 ~ ("-j " fwd "([[:space:]]|$)")) {
          r = $0; sub(/^-A /, "-D ", r); m_del[++mdn] = r; next
        }
      }
    }
    t == "nat" && cmd == "iptables" && natfix == "1" && /^-A POSTROUTING / {
      if ($0 ~ ("-j " natc "([[:space:]]|$)")) {
        r = $0; sub(/^-A /, "-D ", r); n_del[++ndn] = r; next
      }
    }
    END {
      print "*mangle"
      for (i = 1; i <= mdn; i++) print m_del[i]
      post_next = post_pos + 1
      print "-I POSTROUTING " post_pos " -j " post
      print "-I PREROUTING " pre_pos " -j " pre
      if (hotspot == "1") print "-I FORWARD 1 -j " fwd
      if (cmd == "iptables" && natfix == "1") {
        print "-I POSTROUTING " post_next " -m mark --mark " mp " -j CONNMARK --set-xmark " mrenat
        post_next++
      }
      if (ttlicmp == "1") {
        print "-I POSTROUTING " post_next " -m mark --mark " mp " -j CONNMARK --set-xmark " mttl
        post_next++
      }
      print "-I POSTROUTING " post_next " -m mark --mark " mp " -j MARK --set-xmark 0x0/0x40000000"
      print "COMMIT"
      if (cmd == "iptables" && natfix == "1") {
        print "*nat"
        for (i = 1; i <= ndn; i++) print n_del[i]
        print "-I POSTROUTING 1 -j " natc
        print "COMMIT"
      }
    }')
  [ -n "$hook_in" ] || return 1
  base_dir="${FW_RESTORE_DIR:-${STATE_DIR:-/tmp}}"
  mkdir -p "$base_dir" 2>/dev/null
  hook_tmp="$base_dir/fw_hook_${CMD}.$$.input"
  printf '%s\n' "$hook_in" > "$hook_tmp"
  ipt_restore_exec "$CMD" "$hook_tmp"
  rc=$?
  rm -f "$hook_tmp"
  return "$rc"
}

_fw_hook_main_chains() { # <cmd: iptables|ip6tables> [use_ipt_exec=0|1]
  local CMD="$1"
  local use_exec="${2:-0}"
  if [ "$use_exec" = "1" ] && _fw_hook_main_chains_batch "$CMD"; then
    return 0
  fi
  local post_pos=1
  local pre_pos=1
  local post_next
  if "$CMD" -w -t mangle -C POSTROUTING -j "$BENCH_CHAIN_OUT" 2>/dev/null; then
    post_pos=2
  fi
  if "$CMD" -w -t mangle -C PREROUTING -j "$BENCH_CHAIN_IN" 2>/dev/null; then
    pre_pos=2
  fi
  while "$CMD" -w -t mangle -D POSTROUTING -j "$IPT_GROUP_POST" 2>/dev/null; do :; done
  while "$CMD" -w -t mangle -D PREROUTING -j "$IPT_GROUP_PRE" 2>/dev/null; do :; done
  while "$CMD" -w -t mangle -D POSTROUTING -m mark --mark "$MARK_PROCESSED" -j CONNMARK --set-xmark "$MARK_RENAT" 2>/dev/null; do :; done
  while "$CMD" -w -t mangle -D POSTROUTING -m mark --mark "$MARK_PROCESSED" -j CONNMARK --set-xmark "$MARK_TTL_ICMP" 2>/dev/null; do :; done
  while "$CMD" -w -t mangle -D POSTROUTING -m mark --mark "$MARK_PROCESSED" -j MARK --set-xmark 0x0/0x40000000 2>/dev/null; do :; done

  post_next=$((post_pos + 1))
  _fw_hook_exec "$use_exec" "$CMD" -t mangle -I POSTROUTING "$post_pos" -j "$IPT_GROUP_POST"
  _fw_hook_exec "$use_exec" "$CMD" -t mangle -I PREROUTING "$pre_pos" -j "$IPT_GROUP_PRE"
  if [ "$use_exec" = "1" ] && [ "$ENABLE_HOTSPOT" = "1" ]; then
    while "$CMD" -w -t mangle -D FORWARD -j "$IPT_GROUP_FWD" 2>/dev/null; do :; done
    ipt_exec "$CMD" -t mangle -I FORWARD 1 -j "$IPT_GROUP_FWD"
  fi
  if [ "$CMD" = "iptables" ] && [ "$NAT_FIX" = "1" ]; then
    if _fw_hook_exec "$use_exec" "$CMD" -t mangle -I POSTROUTING "$post_next" -m mark --mark "$MARK_PROCESSED" -j CONNMARK --set-xmark "$MARK_RENAT" 2>/dev/null; then
      post_next=$((post_next + 1))
    fi
    while "$CMD" -w -t nat -D POSTROUTING -j "$IPT_GROUP_NAT" 2>/dev/null; do :; done
    _fw_hook_exec "$use_exec" "$CMD" -t nat -I POSTROUTING 1 -j "$IPT_GROUP_NAT"
  fi
  if [ "$FILTER_TTL_ICMP" = "1" ]; then
    if _fw_hook_exec "$use_exec" "$CMD" -t mangle -I POSTROUTING "$post_next" -m mark --mark "$MARK_PROCESSED" -j CONNMARK --set-xmark "$MARK_TTL_ICMP" 2>/dev/null; then
      post_next=$((post_next + 1))
    fi
  fi
  _fw_hook_exec "$use_exec" "$CMD" -t mangle -I POSTROUTING "$post_next" -m mark --mark "$MARK_PROCESSED" -j MARK --set-xmark 0x0/0x40000000 2>/dev/null || true
}

_firewall_start_restore() {
  local CMD="$1" rules
  [ -n "$FW_RESTORE_DIR" ] || FW_RESTORE_DIR="$STATE_DIR/firewall-restore"
  mkdir -p "$FW_RESTORE_DIR" 2>/dev/null
  rules="${FW_RESTORE_DIR}/${CMD}.$$.input"

  command -v "${CMD}-restore" >/dev/null 2>&1 || return 1
  FW_PROBE_CMD="$CMD"
  FW_BATCH_BUF=""
  # use existing builder to populate same rules
  local build_rc=0
  _firewall_start _fw_batch_cmd || build_rc=$?
  if [ "$build_rc" -ne 0 ]; then
    FW_PROBE_CMD=""
    FW_BATCH_BUF=""
    if [ "$build_rc" -eq 2 ]; then
      _firewall_stop "$CMD" >/dev/null 2>&1 || true
      return 2
    fi
    return 1
  fi
  FW_PROBE_CMD=""

  printf '%s' "$FW_BATCH_BUF" | awk '
    {
      i = index($0, "|"); t = substr($0, 1, i - 1); line = substr($0, i + 1)
      if (!(t in seen)) { order[++n] = t; seen[t] = 1 }
      if (line ~ /^-N /) {
        ch = substr(line, 4)
        buf[t] = buf[t] ":" ch " - [0:0]\n"
      } else {
        buf[t] = buf[t] line "\n"
      }
    }
    END {
      for (j = 1; j <= n; j++) {
        t = order[j]
        print "*" t
        printf "%s", buf[t]
        print "COMMIT"
      }
    }' > "$rules"
  FW_BATCH_BUF=""

  local rc
  ipt_restore_exec "$CMD" "$rules"
  rc=$?
  rm -f "$rules"

  if [ "$rc" -eq 0 ]; then
    _fw_hook_main_chains "$CMD" 1
  fi
  return "$rc"
}

_fw_add_mss_clamp() { # <cmd> <real_cmd> <chain> <out_if> <tcp_ports>
  local CMD="$1" REAL_CMD="$2" CHAIN="$3" OUT="$4" TP="$5" mss_val
  if [ -z "$TCP_MSS_CLAMP" ] || [ "$TCP_MSS_CLAMP" = "0" ] || [ -z "$TP" ]; then
    return 0
  fi
  mss_val="$TCP_MSS_CLAMP"
  case "$mss_val" in ''|*[!0-9]*) return 0 ;; esac
  [ "$mss_val" = "1" ] && mss_val=536
  # IPv6 minimum link MTU is 1280 bytes (40 IPv6 + 20 TCP = 1220 max MSS)
  if [ "$REAL_CMD" = "ip6tables" ] && [ "$mss_val" -lt 1220 ] 2>/dev/null; then
    mss_val=1220
  fi
  has_ipt_feature "$REAL_CMD" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$mss_val" || return 0
  _fw_add_rule "$CMD" "$CHAIN" "$OUT" tcp dports "$TP" "--tcp-flags syn,rst syn" "-j TCPMSS --set-mss $mss_val"
}

# Rules for one packet path: POSTROUTING/PREROUTING for locally generated
# traffic, FORWARD for hotspot clients. Only FWD lacks the "already processed"
# RETURN guards and the NAT fix; the rest of the rule order is identical.
_fw_flow_rules() { # <cmd> <real_cmd> <out_chain> <in_chain> <out_if> <in_if> <fwd:0|1>
  local CMD="$1" REAL_CMD="$2" OC="$3" IC="$4" OUT="$5" IN="$6" FWD="$7"
  local UP="$IPT_UDP_EFF" TP="$IPT_TCP_PORTS"

  if [ "$FWD" = "0" ]; then
    # don't requeue packets already processed by nfqws2
    $CMD -w -t mangle -A $OC $OUT -m mark --mark $MARK_PROCESSED -j RETURN
    $CMD -w -t mangle -A $IC $IN -m mark --mark $MARK_PROCESSED -j RETURN
  fi

  # TCP MSS Clamping must run BEFORE terminal NFQUEUE on SYN (packet #1)
  _fw_add_mss_clamp "$CMD" "$REAL_CMD" $OC "$OUT" "$TP"

  # outgoing
  [ -n "$UP" ] && _fw_add_rule "$CMD" $OC "$OUT" udp dports "$UP" "" "$TARGET_OUT_UDP"
  [ -n "$TP" ] && _fw_add_rule "$CMD" $OC "$OUT" tcp dports "$TP" "" "$TARGET_OUT_TCP"

  # FIN/RST go to nfqws for clean conntrack
  if [ -n "$TP" ]; then
    _fw_add_rule "$CMD" $OC "$OUT" tcp dports "$TP" "--tcp-flags fin fin" "$JNFQ"
    _fw_add_rule "$CMD" $OC "$OUT" tcp dports "$TP" "--tcp-flags rst rst" "$JNFQ"
  fi

  # NAT fix for UDP (matches the connmark saved in mangle POSTROUTING)
  if [ "$FWD" = "0" ]; then
    if [ "$REAL_CMD" = "iptables" ] && [ "$NAT_FIX" = "1" ] && [ -n "$UP" ]; then
      $CMD -w -t nat -A $IPT_GROUP_NAT $OUT -p udp -m connmark --mark $MARK_RENAT -j MASQUERADE
    fi
  fi

  # incoming
  if [ -n "$TP" ]; then
    _fw_add_rule "$CMD" $IC "$IN" tcp sports "$TP" "--tcp-flags syn,ack syn,ack" "$JNFQ"
    _fw_add_rule "$CMD" $IC "$IN" tcp sports "$TP" "--tcp-flags fin fin" "$JNFQ"
    _fw_add_rule "$CMD" $IC "$IN" tcp sports "$TP" "--tcp-flags rst rst" "$JNFQ"
  fi
  [ -n "$UP" ] && _fw_add_rule "$CMD" $IC "$IN" udp sports "$UP" "" "$TARGET_IN_UDP"
  [ -n "$TP" ] && _fw_add_rule "$CMD" $IC "$IN" tcp sports "$TP" "" "$TARGET_IN_TCP"
}

_firewall_start() {
  local CMD="$1" REAL_CMD="${FW_PROBE_CMD:-$1}" IF ex

  local strat_limits
  strat_limits=$(get_strategy_packet_limits "$CONFFILE")
  set -- $strat_limits
  TCP_PKT_OUT="${1:-$PKT_LIMIT_OUT}"
  TCP_PKT_IN="${2:-$PKT_LIMIT_IN}"
  UDP_PKT_OUT="${3:-$PKT_LIMIT_OUT}"
  UDP_PKT_IN="${4:-$PKT_LIMIT_IN}"

  if [ "${AUTO_PORTS:-0}" = "1" ] || [ "$TCP_PORTS" = "auto" ]; then
    local auto_tp
    auto_tp=$(collect_capture_ports tcp)
    IPT_TCP_PORTS="${auto_tp:-80,443}"
  else
    IPT_TCP_PORTS=$(printf '%s' "$TCP_PORTS" | tr '-' ':')
  fi

  if [ "${AUTO_PORTS:-0}" = "1" ] || [ "$UDP_PORTS" = "auto" ]; then
    local auto_up
    auto_up=$(collect_capture_ports udp)
    IPT_UDP_EFF="$auto_up"
  else
    IPT_UDP_EFF=$(printf '%s' "$UDP_PORTS" | tr '-' ':')
  fi
  [ "$BLOCK_QUIC" = "1" ] && IPT_UDP_EFF=$(port_list_without "$IPT_UDP_EFF" 443)
  if [ "$CALLS_BYPASS" = "1" ]; then
    IPT_UDP_EFF=$(port_list_add "$IPT_UDP_EFF" 590:1400 3478:3482)
    IPT_TCP_PORTS=$(port_list_add "$IPT_TCP_PORTS" 5222)
  fi

  LIMITER=$(detect_limiter "$REAL_CMD")
  [ "$REAL_CMD" = "iptables" ] && echo "$LIMITER" > "$STATE_DIR/limiter" 2>/dev/null

  JNFQ="-j NFQUEUE --queue-num $NFQUEUE_NUM --queue-bypass"
  case "$LIMITER" in
    connbytes)
      TARGET_OUT_TCP="-m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:$TCP_PKT_OUT $JNFQ"
      TARGET_IN_TCP="-m connbytes --connbytes-dir=reply --connbytes-mode=packets --connbytes 1:$TCP_PKT_IN $JNFQ"
      TARGET_OUT_UDP="-m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:$UDP_PKT_OUT $JNFQ"
      TARGET_IN_UDP="-m connbytes --connbytes-dir=reply --connbytes-mode=packets --connbytes 1:$UDP_PKT_IN $JNFQ"
      ;;
    connmark_out)
      TARGET_OUT_TCP="-j $IPT_GROUP_QOUT"
      TARGET_IN_TCP="-j $IPT_GROUP_QIN"
      TARGET_OUT_UDP="-j $IPT_GROUP_QOUT"
      TARGET_IN_UDP="-j $IPT_GROUP_QIN"
      ;;
  esac

  HAS_MULTIPORT=0
  if has_ipt_feature "$REAL_CMD" -p tcp -m multiport --dports 80,443 -j RETURN; then
    HAS_MULTIPORT=1
  fi

  _fw_chain_reset "$CMD" mangle $IPT_GROUP_POST POSTROUTING
  _fw_chain_reset "$CMD" mangle $IPT_GROUP_PRE PREROUTING

  if [ "$LIMITER" = "connmark_out" ]; then
    # one counter chain serves TCP and UDP, and strategies tune the TCP limits:
    # follow them, falling back to the globals inside get_strategy_packet_limits
    _fw_counter_chain "$CMD" $IPT_GROUP_QOUT $CNT_OUT_MASK $CNT_OUT_STEP "$TCP_PKT_OUT"
    _fw_counter_chain "$CMD" $IPT_GROUP_QIN $CNT_IN_MASK $CNT_IN_STEP "$TCP_PKT_IN"
  fi

  if [ "$REAL_CMD" = "iptables" ]; then
    if [ "$NAT_FIX" = "1" ]; then
      _fw_chain_reset "$CMD" nat $IPT_GROUP_NAT POSTROUTING
    else
      # Hot-disable NAT_FIX=0: drop previously installed nat chain and CONNMARK rule
      _fw_chain_remove "$REAL_CMD" nat $IPT_GROUP_NAT POSTROUTING
      while "$REAL_CMD" -w -t mangle -D POSTROUTING -m mark --mark $MARK_PROCESSED -j CONNMARK --set-xmark $MARK_RENAT 2>/dev/null; do :; done
    fi
  fi

  if [ -z "$ISP_INTERFACE" ]; then
    for ex in $IFACE_EXCLUDE; do
      $CMD -w -t mangle -A $IPT_GROUP_POST -o "$ex" -j RETURN
      $CMD -w -t mangle -A $IPT_GROUP_PRE -i "$ex" -j RETURN
    done
  fi

  if [ "$FILTER_TTL_ICMP" = "1" ]; then
    if [ "$REAL_CMD" = "ip6tables" ]; then
      if has_ipt_feature "$REAL_CMD" -p ipv6-icmp -m icmp6 --icmpv6-type time-exceeded -j DROP; then
        $CMD -w -t mangle -A $IPT_GROUP_PRE -p ipv6-icmp -m icmp6 --icmpv6-type time-exceeded -m connmark --mark "$MARK_TTL_ICMP" -j DROP
      fi
    else
      if has_ipt_feature "$REAL_CMD" -p icmp -m icmp --icmp-type time-exceeded -j DROP; then
        $CMD -w -t mangle -A $IPT_GROUP_PRE -p icmp -m icmp --icmp-type time-exceeded -m connmark --mark "$MARK_TTL_ICMP" -j DROP
      fi
    fi
  fi

  local app_rc=0
  app_rules "$CMD" || app_rc=$?
  if [ "$app_rc" -eq 1 ] && [ "$CMD" = "_fw_batch_cmd" ]; then
    _fw_chain_remove "$REAL_CMD" mangle $IPT_GROUP_APP $IPT_GROUP_POST
  elif [ "$app_rc" -eq 2 ] && [ "$APP_MODE" = "include" ]; then
    # Fail closed for include mode: never route all apps into NFQUEUE when 0 UIDs or xt_owner is missing
    if [ "$CMD" != "_fw_batch_cmd" ]; then
      _firewall_stop "$REAL_CMD" >/dev/null 2>&1 || true
    fi
    return 2
  fi

  if [ "$BLOCK_QUIC" = "1" ]; then
    $CMD -w -t mangle -A $IPT_GROUP_POST -p udp --dport 443 -j DROP
  fi

  if [ -n "$ISP_INTERFACE" ]; then
    for IF in $ISP_INTERFACE; do
      _fw_flow_rules "$CMD" "$REAL_CMD" $IPT_GROUP_POST $IPT_GROUP_PRE "-o $IF" "-i $IF" 0
    done
  else
    _fw_flow_rules "$CMD" "$REAL_CMD" $IPT_GROUP_POST $IPT_GROUP_PRE "" "" 0
  fi

  if [ "$CMD" != "_fw_batch_cmd" ]; then
    _fw_hook_main_chains "$REAL_CMD" 0
  fi

  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    _fw_chain_reset "$CMD" mangle $IPT_GROUP_FWD FORWARD

    $CMD -w -t mangle -A $IPT_GROUP_FWD -m mark --mark $MARK_PROCESSED -j RETURN
    if [ -z "$ISP_INTERFACE" ]; then
      for ex in $IFACE_EXCLUDE; do
        $CMD -w -t mangle -A $IPT_GROUP_FWD -o "$ex" -j RETURN
        $CMD -w -t mangle -A $IPT_GROUP_FWD -i "$ex" -j RETURN
      done
    fi

    if [ "$BLOCK_QUIC" = "1" ]; then
      $CMD -w -t mangle -A $IPT_GROUP_FWD -p udp --dport 443 -j DROP
    fi

    if [ -n "$ISP_INTERFACE" ]; then
      for IF in $ISP_INTERFACE; do
        _fw_flow_rules "$CMD" "$REAL_CMD" $IPT_GROUP_FWD $IPT_GROUP_FWD "-o $IF" "-i $IF" 1
      done
    else
      _fw_flow_rules "$CMD" "$REAL_CMD" $IPT_GROUP_FWD $IPT_GROUP_FWD "" "" 1
    fi

    $CMD -w -t mangle -I FORWARD 1 -j $IPT_GROUP_FWD
  else
    # hotspot bypass is off: drop a jump and chain left by an earlier start.
    # It is done on the kernel directly, not through the batch buffer: deletes
    # are not buffered at all, and a `-F`/`-X` for a chain missing from that
    # transaction makes iptables-restore fail (then nothing starts).
    if "$REAL_CMD" -w -t mangle -S $IPT_GROUP_FWD >/dev/null 2>&1; then
      _fw_chain_remove "$REAL_CMD" mangle $IPT_GROUP_FWD FORWARD
    fi
  fi
}


_firewall_stop_batch() { # <iptables|ip6tables> [include_mq=0|1]
  local CMD="$1" include_mq="${2:-0}" save_out in r_rc stop_tmp
  if ! command -v "$CMD-save" >/dev/null 2>&1 || ! command -v "$CMD-restore" >/dev/null 2>&1; then
    return 1
  fi
  save_out=$("$CMD-save" 2>/dev/null) || return 1
  [ -n "$save_out" ] || return 0
  case "$save_out" in
    *":$BENCH_CHAIN_OUT "*|*":$BENCH_CHAIN_IN "*) _FW_SAW_BENCH=1 ;;
  esac
  in=$(printf '%s\n' "$save_out" | awk -v cmd="$CMD" -v inc_mq="$include_mq" \
    -v mchains=" $IPT_GROUP_POST $IPT_GROUP_PRE $IPT_GROUP_FWD $IPT_GROUP_QOUT $IPT_GROUP_QIN $IPT_GROUP_APP " \
    -v natc="$IPT_GROUP_NAT" -v mqc="$IPT_GROUP_MQ" \
    -v mp="$MARK_PROCESSED" -v mrenat="$MARK_RENAT" -v mttl="$MARK_TTL_ICMP" "$_AWK_IPT_FUNCS"'
    function is_ours(tbl, ch) {
      if (tbl == "mangle") return index(mchains, " " ch " ") > 0
      if (tbl == "nat" && cmd == "iptables") return ch == natc
      if (tbl == "filter" && inc_mq == "1") return ch == mqc
      return 0
    }
    /^\*/ {
      t = substr($0, 2)
      if (!(t in tseen)) { tseen[t] = 1; torder[++nt] = t }
      next
    }
    /^:/ {
      c = substr($1, 2)
      if (is_ours(t, c)) {
        mc[t] = mc[t] + 1
        own[t, mc[t]] = c
      }
      next
    }
    /^-A / && !is_ours(t, $2) {
      matched = 0
      for (i = 3; i < NF; i++) {
        if ($i == "-j" && is_ours(t, $(i + 1))) { matched = 1; break }
      }
      if (!matched && t == "mangle" && $2 == "POSTROUTING") {
        mk = get_flag($0, "-m mark --mark ")
        xm = get_flag($0, "--set-xmark ")
        if (mk != "" && xm != "" && nx_eq(mk, mp)) {
          if (nx_eq(xm, "0x0/0x40000000") || nx_eq(xm, mrenat) || nx_eq(xm, mttl)) {
            matched = 1
          }
        }
      }
      if (matched) {
        sub(/^-A /, "-D ")
        nd[t] = nd[t] + 1
        del[t, nd[t]] = $0
      }
    }
    END {
      for (ti = 1; ti <= nt; ti++) {
        tbl = torder[ti]
        n = nd[tbl] + 0; m = mc[tbl] + 0
        if (!n && !m) continue
        print "*" tbl
        for (i = 1; i <= n; i++) print del[tbl, i]
        for (i = 1; i <= m; i++) print "-F " own[tbl, i]
        for (i = 1; i <= m; i++) print "-X " own[tbl, i]
        print "COMMIT"
      }
    }')
  [ -n "$in" ] || return 0
  stop_tmp="${STATE_DIR:-/tmp}/fw_stop.$$.input"
  mkdir -p "${STATE_DIR:-/tmp}" 2>/dev/null
  printf '%s\n' "$in" > "$stop_tmp"
  ipt_restore_exec "$CMD" "$stop_tmp"
  r_rc=$?
  rm -f "$stop_tmp"
  return "$r_rc"
}

_firewall_stop() { # <iptables|ip6tables> [include_mq=0|1]
  local CMD="$1" include_mq="${2:-0}"
  rm -f "$FW_SIG_FILE" 2>/dev/null
  if _firewall_stop_batch "$CMD" "$include_mq"; then
    if [ "$include_mq" = "1" ]; then
      if [ "$CMD" = "iptables" ]; then
        _FW_BATCH_STOP_V4=1
      else
        _FW_BATCH_STOP_V6=1
      fi
    fi
    return 0
  fi
  while $CMD -w -t mangle -D POSTROUTING -m mark --mark $MARK_PROCESSED -j CONNMARK --set-xmark $MARK_RENAT 2>/dev/null; do :; done
  while $CMD -w -t mangle -D POSTROUTING -m mark --mark $MARK_PROCESSED -j CONNMARK --set-xmark $MARK_TTL_ICMP 2>/dev/null; do :; done
  while $CMD -w -t mangle -D POSTROUTING -m mark --mark $MARK_PROCESSED -j MARK --set-xmark 0x0/0x40000000 2>/dev/null; do :; done
  while $CMD -w -t mangle -D POSTROUTING -j $IPT_GROUP_POST 2>/dev/null; do :; done
  while $CMD -w -t mangle -D PREROUTING -j $IPT_GROUP_PRE 2>/dev/null; do :; done
  while $CMD -w -t mangle -D FORWARD -j $IPT_GROUP_FWD 2>/dev/null; do :; done
  $CMD -w -t mangle -F $IPT_GROUP_POST 2>/dev/null; $CMD -w -t mangle -X $IPT_GROUP_POST 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_PRE 2>/dev/null;  $CMD -w -t mangle -X $IPT_GROUP_PRE 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_FWD 2>/dev/null;  $CMD -w -t mangle -X $IPT_GROUP_FWD 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_QOUT 2>/dev/null; $CMD -w -t mangle -X $IPT_GROUP_QOUT 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_QIN 2>/dev/null;  $CMD -w -t mangle -X $IPT_GROUP_QIN 2>/dev/null
  $CMD -w -t mangle -F $IPT_GROUP_APP 2>/dev/null; $CMD -w -t mangle -X $IPT_GROUP_APP 2>/dev/null
  if [ "$CMD" = "iptables" ]; then
    while $CMD -w -t nat -D POSTROUTING -j $IPT_GROUP_NAT 2>/dev/null; do :; done
    $CMD -w -t nat -F $IPT_GROUP_NAT 2>/dev/null; $CMD -w -t nat -X $IPT_GROUP_NAT 2>/dev/null
  fi
  return 0
}

# Meta QUIC: immediate REJECT (ICMP port unreachable) instead of silent drop,
# forcing apps (Instagram, Facebook) to fall back to TCP immediately. Filter
# table is used because mangle does not support REJECT targets.
_meta_quic_reject() { # <cmd> <rule args...> -> 1 if REJECT is unsupported
  local C="$1"
  shift
  "$C" -w -t filter -A "$IPT_GROUP_MQ" "$@" 2>/dev/null && return 0
  log_msg "$C: no REJECT support — Meta QUIC reject is unavailable"
  "$C" -w -t filter -F "$IPT_GROUP_MQ" 2>/dev/null
  "$C" -w -t filter -X "$IPT_GROUP_MQ" 2>/dev/null
  return 1
}

_meta_quic_chain() { # <iptables|ip6tables> <nets> <reject-with>
  local C="$1" n ex uids chunk
  command -v "$C" >/dev/null 2>&1 || return 0
  $C -w -t filter -N $IPT_GROUP_MQ 2>/dev/null || return 0
  for ex in $IFACE_EXCLUDE; do
    $C -w -t filter -A $IPT_GROUP_MQ -o "$ex" -j RETURN 2>/dev/null || true
  done
  n=$(printf '%s' "$2" | tr -s ' ' ',')
  if app_mode_active && [ -s "$APP_UIDS_FILE" ] && has_ipt_feature "$C" -m owner --uid-owner 0 -j RETURN; then
    uids=$(cat "$APP_UIDS_FILE" 2>/dev/null | tr ',' '\n' | grep -E '^[0-9]+$' | sort -n -u)
    if [ "$APP_MODE" = "exclude" ]; then
      # listed apps stay untouched, everything else is rejected
      for chunk in $uids; do
        $C -w -t filter -A $IPT_GROUP_MQ -m owner --uid-owner "$chunk" -j RETURN 2>/dev/null || true
      done
      _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -j REJECT --reject-with "$3" || return 0
    else
      # only the listed apps are rejected
      for chunk in $uids; do
        _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -m owner --uid-owner "$chunk" -j REJECT --reject-with "$3" || return 0
      done
    fi
  else
    _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -j REJECT --reject-with "$3" || return 0
  fi
  $C -w -t filter -I OUTPUT 1 -j $IPT_GROUP_MQ
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    $C -w -t filter -I FORWARD 1 -j $IPT_GROUP_MQ 2>/dev/null
  fi
  return 0
}
meta_quic_stop() {
  local C
  for C in iptables ip6tables; do
    command -v "$C" >/dev/null 2>&1 || continue
    _fw_chain_remove "$C" filter $IPT_GROUP_MQ OUTPUT FORWARD
  done
  return 0
}
meta_quic_start() {
  meta_quic_stop
  [ "$META_QUIC_REJECT" = "1" ] || return 0
  _meta_quic_chain iptables "$META_NET4" icmp-port-unreachable
  if [ "$IPV6_ENABLED" != "0" ]; then
    _meta_quic_chain ip6tables "$META_NET6" icmp6-port-unreachable
  fi
}

bpf_offload_detach() {
  local tc_bin="/system/bin/tc"
  if [ ! -x "$tc_bin" ]; then
    if ! command -v tc >/dev/null 2>&1; then
      return 0
    fi
    tc_bin="tc"
  fi
  local _np d _ost out spec
  for _np in /sys/class/net/*; do
    [ -e "$_np" ] || continue
    d="${_np##*/}"
    case "$d" in
      rndis*|usb*|ncm*|wlan*|ap*|softap*|eth*|bt-pan*|pan*) ;;
      *) continue ;;
    esac
    if [ -r "$_np/operstate" ]; then
      _ost=$(cat "$_np/operstate" 2>/dev/null)
      case "$_ost" in
        down|dormant|notpresent) continue ;;
      esac
    fi
    out=$("$tc_bin" filter show dev "$d" ingress 2>/dev/null)
    case "$out" in
      *schedcls_tether_*)
        for spec in $(printf '%s\n' "$out" | awk '/schedcls_tether_/ {
            p=""; r=""
            for (i=1; i<NF; i++) { if ($i=="protocol") p=$(i+1); if ($i=="pref") r=$(i+1) }
            if (p!="" && r!="") print p ":" r }' | sort -u); do
          "$tc_bin" filter del dev "$d" ingress protocol "${spec%%:*}" pref "${spec#*:}" 2>/dev/null || true
        done
        ;;
    esac
  done
}

apply_tether_offload() {
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    if [ "${SVC_PREVALIDATED:-0}" != "1" ] || [ ! -f "$TETHER_OFFLOAD_STATE" ]; then
      if ! command -v settings >/dev/null 2>&1; then
        return 0
      fi
      if [ ! -f "$TETHER_OFFLOAD_STATE" ]; then
        {
          echo "setting=$(settings get global tether_offload_disabled 2>/dev/null)"
          if command -v device_config >/dev/null 2>&1; then
            echo "bpf=$(device_config get tethering override_bpf_offload 2>/dev/null)"
          fi
        } > "$TETHER_OFFLOAD_STATE" 2>/dev/null || true
      fi
      settings put global tether_offload_disabled 1 2>/dev/null || true
      if command -v device_config >/dev/null 2>&1; then
        device_config put tethering override_bpf_offload false 2>/dev/null || true
      fi
      if [ ! -f "$STATE_DIR/tether_dun_orig" ]; then
        settings get global tether_dun_required 2>/dev/null > "$STATE_DIR/tether_dun_orig" || true
      fi
      settings put global tether_dun_required 0 2>/dev/null || true
    fi
    bpf_offload_detach
    local udev
    for udev in /sys/class/net/rndis* /sys/class/net/usb* /sys/class/net/ncm*; do
      if [ -d "$udev" ]; then
        ip link set dev "${udev##*/}" txqueuelen 1000 2>/dev/null || true
      fi
    done
  else
    restore_tether_offload
  fi
}

restore_tether_offload() {
  if [ -f "$TETHER_OFFLOAD_STATE" ]; then
    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
      key="${line%%=*}"
      val="${line#*=}"
      case "$key" in
        setting)
          case "$val" in
            ""|null) settings delete global tether_offload_disabled 2>/dev/null || true ;;
            *)       settings put global tether_offload_disabled "$val" 2>/dev/null || true ;;
          esac
          ;;
        bpf)
          if command -v device_config >/dev/null 2>&1; then
            case "$val" in
              ""|null) device_config delete tethering override_bpf_offload 2>/dev/null || true ;;
              *)       device_config put tethering override_bpf_offload "$val" 2>/dev/null || true ;;
            esac
          fi
          ;;
      esac
    done < "$TETHER_OFFLOAD_STATE"
    rm -f "$TETHER_OFFLOAD_STATE" 2>/dev/null || true
  fi
  if [ -f "$STATE_DIR/tether_dun_orig" ] && command -v settings >/dev/null 2>&1; then
    local dun_val
    dun_val=$(cat "$STATE_DIR/tether_dun_orig" 2>/dev/null | tr -d '\r\n')
    case "$dun_val" in
      ""|null) settings delete global tether_dun_required 2>/dev/null || true ;;
      *)       settings put global tether_dun_required "$dun_val" 2>/dev/null || true ;;
    esac
    rm -f "$STATE_DIR/tether_dun_orig" 2>/dev/null || true
  fi
}

# Apply one address family: iptables-restore when available (one transaction),
# otherwise rule by rule. rc 2 means "fail closed" (include mode without UIDs):
# the caller must tear both families down, so it is never retried as a failure.
_fw_start_family() {
  local CMD="$1" rc=0
  if command -v "$CMD-restore" >/dev/null 2>&1; then
    _firewall_start_restore "$CMD" || rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      return 2
    fi
    rc=0
  fi
  _firewall_start "$CMD" || rc=$?
  if [ "$rc" -eq 2 ]; then
    return 2
  fi
  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  return 0
}

_fw_start_abort() {
  _firewall_stop iptables >/dev/null 2>&1 || true
  _firewall_stop ip6tables >/dev/null 2>&1 || true
  meta_quic_stop >/dev/null 2>&1 || true
  FW_IN_START=0
  FW_APP_UIDS=""
  FW_APP_UIDS_SET=0
}

firewall_start() {
  local rc=0 v4_rc=0 v6_rc=0
  FW_IN_START=1
  FW_APP_UIDS=""
  FW_APP_UIDS_SET=0
  sysctl_apply net.netfilter.nf_conntrack_acct 1
  FW_RESTORE_DIR="$STATE_DIR/firewall-restore"
  mkdir -p "$FW_RESTORE_DIR" 2>/dev/null
  _fw_start_family iptables || v4_rc=$?
  if [ "$v4_rc" -eq 2 ]; then
    _fw_start_abort
    return 1
  fi
  if [ "$v4_rc" -ne 0 ]; then
    rc=1
  fi
  if [ "$IPV6_ENABLED" = "0" ]; then
    _firewall_stop ip6tables >/dev/null 2>&1 || true
  else
    _fw_start_family ip6tables || v6_rc=$?
  fi
  FW_IN_START=0
  FW_APP_UIDS=""
  FW_APP_UIDS_SET=0
  if [ "$v6_rc" -eq 2 ]; then
    _fw_start_abort
    return 1
  fi
  if [ "$v6_rc" -ne 0 ]; then
    rc=1
  fi
  if [ "$IPV6_ENABLED" = "1" ] && ! _firewall_family_ok ip6tables; then
    # logged on start, not on every watchdog re-apply; the doctor keeps showing it
    [ -f "$DESIRED_FILE" ] || log_msg "Error: ip6tables rules failed to apply — IPv6 traffic is not intercepted"
    rc=1
  fi
  meta_quic_start
  apply_tether_offload
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$(firewall_signature)" > "$FW_SIG_FILE" 2>/dev/null || true
  else
    rm -f "$FW_SIG_FILE" 2>/dev/null
  fi
  return $rc
}

firewall_signature() {
  local lim ap="" app_sig="" caps=""
  lim=$(get_strategy_packet_limits "$CONFFILE")
  if [ "$AUTO_PORTS" = "1" ]; then
    ap="$(collect_capture_ports tcp)|$(collect_capture_ports udp)"
  fi
  if app_mode_active; then
    app_sig=$(stat -c '%Y:%s' "$CONFDIR/apps.list" 2>/dev/null || wc -c < "$CONFDIR/apps.list" 2>/dev/null || echo 1)
  fi
  if [ -n "$MOCK_IPT_FEATURES" ]; then
    caps="m:$MOCK_IPT_FEATURES"
  fi
  printf '%s\n' "v6=$IPV6_ENABLED|tp=$TCP_PORTS|up=$UDP_PORTS|q=$NFQUEUE_NUM|po=$PKT_LIMIT_OUT|pi=$PKT_LIMIT_IN|lim=$lim|bq=$BLOCK_QUIC|nf=$NAT_FIX|am=$APP_MODE:$app_sig|cb=$CALLS_BYPASS|mq=$META_QUIC_REJECT|ti=$FILTER_TTL_ICMP|hs=$ENABLE_HOTSPOT|ap=$AUTO_PORTS:$ap|mc=$TCP_MSS_CLAMP|ii=$ISP_INTERFACE|ie=$IFACE_EXCLUDE|$caps"
}

_firewall_family_ok() {
  local CMD="$1" out
  if command -v "$CMD-save" >/dev/null 2>&1; then
    out=$("$CMD-save" -t mangle 2>/dev/null)
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | awk -v p="$IPT_GROUP_POST" -v q="$IPT_GROUP_PRE" '
        /^-A POSTROUTING / && $0 ~ ("-j " p "([[:space:]]|$)") { pj = 1 }
        /^-A PREROUTING /  && $0 ~ ("-j " q "([[:space:]]|$)") { qj = 1 }
        $0 ~ ("^-A " p " ") && ($0 ~ /NFQUEUE|nfqws_qout/) { pr = 1 }
        $0 ~ ("^-A " q " ") && ($0 ~ /NFQUEUE|nfqws_qin/)  { qr = 1 }
        END { exit (pj && qj && pr && qr) ? 0 : 1 }'
      return $?
    fi
  fi
  "$CMD" -w -t mangle -C POSTROUTING -j "$IPT_GROUP_POST" 2>/dev/null || return 1
  "$CMD" -w -t mangle -C PREROUTING -j "$IPT_GROUP_PRE" 2>/dev/null || return 1
  "$CMD" -w -t mangle -S "$IPT_GROUP_POST" 2>/dev/null | grep -qE -- 'NFQUEUE|nfqws_qout' || return 1
  "$CMD" -w -t mangle -S "$IPT_GROUP_PRE" 2>/dev/null | grep -qE -- 'NFQUEUE|nfqws_qin'
}

firewall_stop() {
  local rc=0
  rm -f "$FW_SIG_FILE" 2>/dev/null
  _FW_BATCH_STOP_V4=0
  _FW_BATCH_STOP_V6=0
  _FW_SAW_BENCH=0
  _firewall_stop iptables 1 || rc=1
  _firewall_stop ip6tables 1 || rc=1
  if [ "$_FW_BATCH_STOP_V4" != "1" ] || [ "$_FW_BATCH_STOP_V6" != "1" ]; then
    meta_quic_stop
  fi
  if [ "${SVC_REPLACING:-0}" != "1" ]; then
    restore_tether_offload
  fi
  return $rc
}

firewall_ok() {
  _firewall_family_ok iptables || return 1
  [ "$IPV6_ENABLED" = "0" ] || _firewall_family_ok ip6tables
}

# Leading zeros in --set-xmark are not stable across iptables versions
# (0x00100000 is printed as 0x100000), so compare the two halves by text.
_xmark_same() { # <a> <b> — both 0xVALUE/0xMASK
  local av="${1%%/*}" am="${1#*/}" bv="${2%%/*}" bm="${2#*/}"
  av=${av#0x}; am=${am#0x}; bv=${bv#0x}; bm=${bm#0x}
  while :; do case "$av" in 0?*) av=${av#0} ;; *) break ;; esac; done
  while :; do case "$am" in 0?*) am=${am#0} ;; *) break ;; esac; done
  while :; do case "$bv" in 0?*) bv=${bv#0} ;; *) break ;; esac; done
  while :; do case "$bm" in 0?*) bm=${bm#0} ;; *) break ;; esac; done
  [ "$av" = "$bv" ] && [ "$am" = "$bm" ]
}

# One iptables-save per family replaces dozens of -C probes: every iptables
# process costs ~50 ms on a phone and this check runs on every stop. The dump
# lists the chains of all tables at once, so a single pass answers whether any
# module chain or mark rule survived.
_firewall_family_any_active() { # <iptables|ip6tables>
  local CMD="$1" out="" table line ch chains x attempt=1
  command -v "$CMD" >/dev/null 2>&1 || return 1
  if command -v "$CMD-save" >/dev/null 2>&1; then
    while [ "$attempt" -le 3 ]; do
      out=$("$CMD-save" 2>/dev/null)
      [ -n "$out" ] && break
      sleep 0.2 2>/dev/null || sleep 1
      attempt=$((attempt + 1))
    done
  fi
  if [ -z "$out" ]; then
    # If mangle table itself does not exist in kernel (e.g. IPv6 off), family is inactive
    "$CMD" -w -t mangle -S >/dev/null 2>&1 || return 1
    for ch in $IPT_GROUP_POST $IPT_GROUP_PRE $IPT_GROUP_FWD $IPT_GROUP_QOUT $IPT_GROUP_QIN $IPT_GROUP_APP nfqws_bench_out nfqws_bench_in; do
      "$CMD" -w -t mangle -S "$ch" >/dev/null 2>&1 && return 0
    done
    if [ "$CMD" = "iptables" ]; then
      "$CMD" -w -t nat -S "$IPT_GROUP_NAT" >/dev/null 2>&1 && return 0
    fi
    for ch in $IPT_GROUP_MQ nfqws_smartkill; do
      "$CMD" -w -t filter -S "$ch" >/dev/null 2>&1 && return 0
    done
    # Table exists yet save was unavailable and individual checks saw nothing: verify save not failing on lock
    if command -v "$CMD-save" >/dev/null 2>&1 && ! "$CMD-save" >/dev/null 2>&1; then
      return 0
    fi
    return 1
  fi
  table=""
  while IFS= read -r line; do
    case "$line" in
      '*'*) table=${line#\*}; continue ;;
      ':'*)
        ch=${line%% *}
        ch=${ch#:}
        case "$table" in
          mangle) chains="$IPT_GROUP_POST $IPT_GROUP_PRE $IPT_GROUP_FWD $IPT_GROUP_QOUT $IPT_GROUP_QIN $IPT_GROUP_APP nfqws_bench_out nfqws_bench_in" ;;
          nat)    case "$CMD" in iptables) chains="$IPT_GROUP_NAT" ;; *) continue ;; esac ;;
          filter) chains="$IPT_GROUP_MQ nfqws_smartkill" ;;
          *)      continue ;;
        esac
        case " $chains " in
          *" $ch "*) return 0 ;;
        esac
        ;;
      '-A'*)
        [ "$table" = "mangle" ] || continue
        case "$line" in
          *"-m mark --mark $MARK_PROCESSED "*"--set-xmark "*)
            x=${line##*--set-xmark }
            x=${x%% *}
            if _xmark_same "$x" "0x0/0x40000000"; then return 0; fi
            if _xmark_same "$x" "$MARK_RENAT"; then return 0; fi
            if _xmark_same "$x" "$MARK_TTL_ICMP"; then return 0; fi
            ;;
        esac
        ;;
    esac
  done <<EOF
$out
EOF
  return 1
}

# Logical OR check used by stop(): succeeds (returns 0) if ANY module rule or chain
# remains in IPv4 or IPv6 mangle/nat/filter tables so partial cleanup is caught.
firewall_any_active() {
  _firewall_family_any_active iptables && return 0
  _firewall_family_any_active ip6tables && return 0
  return 1
}

# ── Parallel strategy bench: naming & cleanup ────────────────────────────
# Benchmark runs private instances with dedicated queues and rules before
# service chains. Cleanup is placed here to guarantee a clean state on stop
# even if bench was interrupted with SIGKILL.
BENCH_CHAIN_OUT="nfqws_bench_out"
BENCH_CHAIN_IN="nfqws_bench_in"
BENCH_SLOTS_MAX=4

bench_slot_stop() { # <i> — stop instance and clean files
  local i="$1" pid w=0
  # Separate line: in `local i="$1" pidf="...$i..."` the shell expands $i before
  # assignment, pointing to the caller's slot instead of the argument.
  local pidf="$STATE_DIR/bench_slot.$i.pid"
  if [ -f "$pidf" ]; then
    pid=$(cat "$pidf" 2>/dev/null)
    case "$pid" in
      ''|0|*[!0-9]*) ;;
      *)
        # Protect against PID reuse: kill only our own instance
        if kill -0 "$pid" 2>/dev/null && pid_is_ours "$pid"; then
          kill -TERM "$pid" 2>/dev/null
          while [ "$w" -lt 10 ]; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2 2>/dev/null || sleep 1
            w=$((w + 1))
          done
          kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
        fi ;;
    esac
    rm -f "$pidf"
  fi
  rm -f "$STATE_DIR/bench_slot.$i.conf" "$STATE_DIR/bench_slot.$i.conf.raw" \
        "$STATE_DIR/bench_slot.$i.log" "$STATE_DIR/bench_slot.$i.ready."*
  return 0
}

bench_chains_down() {
  local C
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && ! command -v ip6tables >/dev/null 2>&1 && continue
    while $C -w -t mangle -D POSTROUTING -j $BENCH_CHAIN_OUT 2>/dev/null; do :; done
    while $C -w -t mangle -D PREROUTING -j $BENCH_CHAIN_IN 2>/dev/null; do :; done
    $C -w -t mangle -F $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -F $BENCH_CHAIN_IN 2>/dev/null
    $C -w -t mangle -X $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -X $BENCH_CHAIN_IN 2>/dev/null
  done
  return 0
}

bench_purge() { # Purge leftover slot instances and iptables chains
  local i=0
  while [ "$i" -lt "$BENCH_SLOTS_MAX" ]; do
    bench_slot_stop "$i"
    i=$((i + 1))
  done
  bench_chains_down
  bench_wakelock_release
}

# Return 0 if benchmark left chains or pidfiles behind
bench_leftovers() {
  local i=0 c out
  while [ "$i" -lt "$BENCH_SLOTS_MAX" ]; do
    [ -f "$STATE_DIR/bench_slot.$i.pid" ] && return 0
    i=$((i + 1))
  done
  for c in iptables ip6tables; do
    command -v "$c" >/dev/null 2>&1 || continue
    if command -v "$c-save" >/dev/null 2>&1; then
      out=$("$c-save" -t mangle 2>/dev/null)
      if [ -n "$out" ]; then
        case "$out" in
          *":$BENCH_CHAIN_OUT "*|*":$BENCH_CHAIN_IN "*) return 0 ;;
        esac
        continue
      fi
    fi
    "$c" -w -t mangle -S "$BENCH_CHAIN_OUT" >/dev/null 2>&1 && return 0
    "$c" -w -t mangle -S "$BENCH_CHAIN_IN" >/dev/null 2>&1 && return 0
  done
  return 1
}

# Some ROMs freeze the app cgroup the root process started in; move it to the
# root cgroup (v2), which is not frozen. Best-effort.
# -w first: dash reports a redirect open() error before 2>/dev/null applies.
unfreeze_process() { # [pid]
  local p="${1:-$$}"
  [ -z "$p" ] && return 0
  [ -d "/proc/$p" ] || return 0
  if [ -w "/proc/$p/oom_score_adj" ] 2>/dev/null; then
    echo -1000 > "/proc/$p/oom_score_adj" 2>/dev/null
  elif [ -w "/proc/$p/oom_adj" ] 2>/dev/null; then
    echo -17 > "/proc/$p/oom_adj" 2>/dev/null
  fi
  if [ -w /sys/fs/cgroup/cgroup.procs ] 2>/dev/null; then
    echo "$p" > /sys/fs/cgroup/cgroup.procs 2>/dev/null
  fi
  if [ -w /dev/cpuset/cgroup.procs ] 2>/dev/null; then
    echo "$p" > /dev/cpuset/cgroup.procs 2>/dev/null
  fi
  return 0
}

protect_process() {   # $1 - PID; default: current process
  local p="${1:-$$}"
  [ -z "$p" ] && return 0
  [ -d "/proc/$p" ] || return 0
  unfreeze_process "$p"
  if command -v renice >/dev/null 2>&1; then
    renice -n -20 -p "$p" >/dev/null 2>&1 || renice -20 "$p" >/dev/null 2>&1 || true
  fi
  if [ "${CPU_AFFINITY:-1}" != "0" ]; then
    apply_cpu_affinity "$p"
  fi
  return 0
}

# Bind process to energy-efficient LITTLE CPU cores to avoid waking power-hungry
# performance/prime cores on background packet processing. Best-effort.
apply_cpu_affinity() { # $1 - PID
  local p="${1:-$$}"
  [ -z "$p" ] && return 0
  [ -d "/proc/$p" ] || return 0
  command -v taskset >/dev/null 2>&1 || return 0

  local online="" max_core=0
  if [ -r /sys/devices/system/cpu/online ]; then
    online=$(cat /sys/devices/system/cpu/online 2>/dev/null)
  fi

  case "$online" in
    *-*) max_core="${online##*-}" ;;
    *)   max_core=0 ;;
  esac

  if [ "$max_core" -ge 3 ] 2>/dev/null; then
    if ! taskset -p -c 0-3 "$p" >/dev/null 2>&1; then
      taskset -p 0f "$p" >/dev/null 2>&1 || true
    fi
  elif [ "$max_core" -ge 1 ] 2>/dev/null; then
    if ! taskset -p -c 0-1 "$p" >/dev/null 2>&1; then
      taskset -p 03 "$p" >/dev/null 2>&1 || true
    fi
  fi
  return 0
}

reset_cpu_affinity() { # $1 - PID: restore affinity across all online CPUs
  local p="${1:-$$}" online="" max_core=0 mask=""
  [ -n "$p" ] || return 0
  [ -d "/proc/$p" ] || return 0
  command -v taskset >/dev/null 2>&1 || return 0
  if [ -r /sys/devices/system/cpu/online ]; then
    online=$(tr -d ' \t\r\n' < /sys/devices/system/cpu/online 2>/dev/null)
  fi
  case "$online" in
    *-*) max_core="${online##*-}" ;;
    '')  online="0"; max_core=0 ;;
    *)   max_core="$online" ;;
  esac
  if ! taskset -p -c "$online" "$p" >/dev/null 2>&1; then
    case "$max_core" in ''|*[!0-9]*) max_core=3 ;; esac
    mask=$(awk -v m="$max_core" 'BEGIN { s = 0; v = 1; for (i = 0; i <= m && i < 31; i++) { s += v; v *= 2 } printf "%x", (s > 0 ? s : 1) }')
    taskset -p "$mask" "$p" >/dev/null 2>&1 || true
  fi
  return 0
}

# Partition wakelock blocks deep sleep while the service runs; costs battery, so
# opt-in only (WAKELOCK=1). The name must match the module.prop id exactly or the
# lock is never released (checked by test_data.sh).
acquire_wakelock() {
  [ "$WAKELOCK" = "1" ] || return 0
  [ -w /sys/power/wake_lock ] 2>/dev/null && echo "nfqws2-android" > /sys/power/wake_lock 2>/dev/null
  return 0
}
# release regardless of WAKELOCK: a stale lock is never freed otherwise
release_wakelock() {
  [ -w /sys/power/wake_unlock ] 2>/dev/null || return 0
  echo "nfqws2-android" > /sys/power/wake_unlock 2>/dev/null
  return 0
}
bench_wakelock_acquire() {
  [ -n "$MOCKBIN" ] && return 0
  if [ -w /sys/power/wake_lock ] 2>/dev/null; then
    echo "nfqws2_bench" > /sys/power/wake_lock 2>/dev/null
  fi
  return 0
}
bench_wakelock_release() {
  [ -w /sys/power/wake_unlock ] 2>/dev/null || return 0
  echo "nfqws2_bench" > /sys/power/wake_unlock 2>/dev/null
  return 0
}

SYSCTL_STATE="$STATE_DIR/sysctls"
# the tests point this at a fixture tree; on the device it is the real one
PROC_SYS_ROOT="${PROC_SYS_ROOT:-/proc/sys}"

_sysctl_write_raw() { # <key> <value> (without updating $SYSCTL_STATE)
  local key="$1" want="$2" node
  node="$PROC_SYS_ROOT/$(printf '%s' "$key" | tr '.' '/')"
  if [ -w "$node" ]; then
    if printf '%s\n' "$want" > "$node" 2>/dev/null; then
      return 0
    fi
  fi
  sysctl -w "$key=$want" >/dev/null 2>&1
}

# Apply a kernel setting and remember the previous value once, so stop() can put
# the phone back the way it was: a stopped module has no business leaving
# netfilter and socket buffers retuned. The node is read and written directly —
# no `sysctl -n`/`-w` processes on every start.
sysctl_apply() { # <key> <value>
  local key="$1" want="$2" node cur
  node="$PROC_SYS_ROOT/$(printf '%s' "$key" | tr '.' '/')"
  [ -e "$node" ] || return 0
  cur=$(tr -d ' \t\r\n' < "$node" 2>/dev/null)
  case "$cur" in ''|*[!0-9]*) cur="" ;; esac
  [ "$cur" = "$want" ] && return 0
  if [ -n "$cur" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null
    grep -q "^$key " "$SYSCTL_STATE" 2>/dev/null || printf '%s %s\n' "$key" "$cur" >> "$SYSCTL_STATE"
  fi
  _sysctl_write_raw "$key" "$want"
  return 0
}

# Only a value we set ourselves is put back: anything changed meanwhile (by the
# system or another tool) is left alone.
sysctl_restore() {
  local key old node now
  [ -f "$SYSCTL_STATE" ] || return 0
  while read -r key old; do
    if [ -z "$key" ] || [ -z "$old" ]; then continue; fi
    node="$PROC_SYS_ROOT/$(printf '%s' "$key" | tr '.' '/')"
    now=$(tr -d ' \t\r\n' < "$node" 2>/dev/null)
    if [ -z "$now" ] || [ "$now" = "$old" ]; then continue; fi
    if [ -w "$node" ]; then
      printf '%s\n' "$old" > "$node" 2>/dev/null
    else
      sysctl -w "$key=$old" >/dev/null 2>&1
    fi
  done < "$SYSCTL_STATE"
  rm -f "$SYSCTL_STATE" 2>/dev/null
  return 0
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

system_config() {
  sysctl_apply net.netfilter.nf_conntrack_checksum 0
  sysctl_apply net.netfilter.nf_conntrack_tcp_be_liberal 1
  sysctl_apply net.ipv4.tcp_timestamps 1
  sysctl_apply net.core.rmem_max 8388608
  sysctl_apply net.core.wmem_max 8388608
  sysctl_apply net.core.rmem_default 2097152
  sysctl_apply net.core.netdev_max_backlog 16384

  # Idle TCP connection lifetime in conntrack: do not shorten.
  # Previously set to 1200s (router value), but an Android phone is not a router:
  # Google push notifications (mtalk.google.com) heartbeat is up to 28 minutes.
  # A 20-minute timeout expired idle connections and caused bursty/delayed push notifications.
  # If previously shortened below 7200s, restore to kernel default (432000s).
  local cur_max="" cur_est=""
  if [ -r "$PROC_SYS_ROOT/net/netfilter/nf_conntrack_max" ]; then
    cur_max=$(tr -d ' \t\r\n' < "$PROC_SYS_ROOT/net/netfilter/nf_conntrack_max" 2>/dev/null)
  else
    cur_max=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)
  fi
  if [ -r "$PROC_SYS_ROOT/net/netfilter/nf_conntrack_tcp_timeout_established" ]; then
    cur_est=$(tr -d ' \t\r\n' < "$PROC_SYS_ROOT/net/netfilter/nf_conntrack_tcp_timeout_established" 2>/dev/null)
  else
    cur_est=$(sysctl -n net.netfilter.nf_conntrack_tcp_timeout_established 2>/dev/null)
  fi
  if [ -n "$cur_est" ] && [ "$cur_est" -lt 7200 ] 2>/dev/null; then
    log_msg "conntrack: nf_conntrack_tcp_timeout_established was $cur_est, restoring 432000 (kernel default): short timeout breaks push notifications"
    _sysctl_write_raw net.netfilter.nf_conntrack_tcp_timeout_established 432000
  fi
  if [ -n "$cur_max" ] && [ "$cur_max" -lt 16384 ] 2>/dev/null; then
    log_msg "conntrack: nf_conntrack_max was $cur_max, raising to 16384 (reference router value)"
    _sysctl_write_raw net.netfilter.nf_conntrack_max 16384
  fi
  if [ "${SVC_PREVALIDATED:-0}" != "1" ]; then
    local _sbid=""
    _sbid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    if [ -z "$_sbid" ] || [ "$_sbid" != "$(cat "$STATE_DIR/stealth_boot" 2>/dev/null)" ]; then
      apply_stealth_hiding
    fi
  fi
  return 0
}

# ── Stealth & root detection hiding (bindhosts-compatible mechanisms) ─────────
# Integrates SuSFS (try_umount, sus_path, sus_mount, kstat spoofing),
# KernelSU native kernel umount, SELinux context cloning, and safe CLI symlinks.

find_susfs_bin() {
  local b=""
  for b in "${SUSFS_BIN:-}" /data/adb/ksu/bin/ksu_susfs /data/adb/ap/bin/ksu_susfs /data/adb/magisk/ksu_susfs; do
    if [ -n "$b" ]; then
      if [ -x "$b" ] || [ -f "$b" ]; then
        echo "$b"
        return 0
      fi
    fi
  done
  return 1
}

detect_stealth_capabilities() {
  local sbin ksud_bin ksud_umount=0 denylist_handler="" dh
  sbin=$(find_susfs_bin 2>/dev/null)
  ksud_bin="${KSUD_BIN:-/data/adb/ksud}"
  if [ -n "$ksud_bin" ]; then
    if [ -x "$ksud_bin" ] || [ -f "$ksud_bin" ]; then
      if "$ksud_bin" kernel 2>&1 | grep -q "umount" >/dev/null 2>&1; then
        ksud_umount=1
      fi
    fi
  fi
  for dh in rezygisk zygisk-assistant zygisk_nohello zygisksu; do
    if [ -d "/data/adb/modules/$dh" ] && [ ! -f "/data/adb/modules/$dh/disable" ]; then
      denylist_handler="$dh"
      break
    fi
  done

  if [ -n "$sbin" ]; then
    printf 'susfs:%s\n' "$sbin"
  elif [ "$ksud_umount" = "1" ]; then
    printf 'ksud_umount\n'
  elif [ -n "$denylist_handler" ]; then
    printf 'denylist:%s\n' "$denylist_handler"
  else
    printf 'none\n'
  fi
}

setup_cli_symlinks() {
  local p magisktmp=""
  for p in /data/adb/ap/bin /data/adb/ksu/bin; do
    if [ -d "$p" ]; then
      ln -sf "$MODDIR/bin/nfqws2-ctl" "$p/nfqws2-ctl" 2>/dev/null || true
      ln -sf "$MODDIR/system/bin/zapret2-status" "$p/zapret2-status" 2>/dev/null || true
    fi
  done
  if [ -w /sbin ]; then
    magisktmp=/sbin
  elif [ -w /debug_ramdisk ]; then
    magisktmp=/debug_ramdisk
  fi
  if [ -n "$magisktmp" ] && [ -x "$MODDIR/bin/nfqws2-ctl" ]; then
    ln -sf "$MODDIR/bin/nfqws2-ctl" "$magisktmp/nfqws2-ctl" 2>/dev/null || true
    ln -sf "$MODDIR/system/bin/zapret2-status" "$magisktmp/zapret2-status" 2>/dev/null || true
  fi
  return 0
}

apply_stealth_hiding() {
  local sbin ksud_bin wrappers ref_ctx f w target
  sbin=$(find_susfs_bin 2>/dev/null)
  ksud_bin="${KSUD_BIN:-/data/adb/ksud}"
  wrappers="nfqws2-ctl zapret2-start zapret2-stop zapret2-restart zapret2-status zapret2-rollback zapret2-bench"

  # 1. SELinux reference context matching /system/bin/sh
  ref_ctx="/system/bin/sh"
  [ -f "$ref_ctx" ] || ref_ctx="/system/bin"
  if [ -d "$MODDIR/system/bin" ]; then
    for w in $wrappers; do
      f="$MODDIR/system/bin/$w"
      if [ -f "$f" ]; then
        chmod 755 "$f" 2>/dev/null || true
        chown 0:0 "$f" 2>/dev/null || true
        chcon --reference="$ref_ctx" "$f" 2>/dev/null || true
      fi
    done
  fi

  # 2. SuSFS hiding integration (KernelSU/APatch + SuSFS kernel patchset)
  if [ -n "$sbin" ]; then
    if [ -d "$MODDIR" ]; then
      "$sbin" add_sus_path "$MODDIR" >/dev/null 2>&1 || true
    fi
    if [ -d "$CONFDIR" ]; then
      "$sbin" add_sus_path "$CONFDIR" >/dev/null 2>&1 || true
    fi

    for w in $wrappers; do
      target="/system/bin/$w"
      "$sbin" add_sus_kstat "$target" >/dev/null 2>&1 || true
      "$sbin" update_sus_kstat "$target" >/dev/null 2>&1 || true
      "$sbin" add_try_umount "$target" 1 >/dev/null 2>&1 || true
      "$sbin" add_try_umount "$target" >/dev/null 2>&1 || true
    done

    "$sbin" add_sus_mount "/system/bin" >/dev/null 2>&1 || true
    "$sbin" add_try_umount "/system/bin" 1 >/dev/null 2>&1 || true
    echo "nfqws2: apply_stealth_hiding - susfs hiding applied via $sbin" >> /dev/kmsg 2>/dev/null || true
  fi

  # 3. KernelSU native kernel umount (KernelSU 22106+)
  if [ -x "$ksud_bin" ]; then
    if "$ksud_bin" kernel 2>&1 | grep -q "umount" >/dev/null 2>&1; then
      for w in $wrappers; do
        "$ksud_bin" kernel umount add "/system/bin/$w" --flags 2 >/dev/null 2>&1 || true
      done
      "$ksud_bin" kernel umount add "/system/bin" --flags 2 >/dev/null 2>&1 || true
      "$ksud_bin" kernel notify-module-mounted >/dev/null 2>&1 || true
      echo "nfqws2: apply_stealth_hiding - ksud kernel umount applied" >> /dev/kmsg 2>/dev/null || true
    fi
  fi

  # 4. Safe root-only CLI symlinks for Termux and root shell
  setup_cli_symlinks
  if [ -d "$STATE_DIR" ] && [ -r /proc/sys/kernel/random/boot_id ]; then
    cat /proc/sys/kernel/random/boot_id > "$STATE_DIR/stealth_boot" 2>/dev/null || true
  fi
  return 0
}

# ---------------------------------------------------------------- batch config import
# A keenetic config has at least 2 key variables.
is_keenetic_config() {
  local f="$1" n
  [ -f "$f" ] || return 1
  n=$(grep -cE '^[[:space:]]*(NFQWS_BASE_ARGS|NFQWS_ARGS|NFQWS2_OPT|NFQWS_ARGS_QUIC|NFQWS_ARGS_UDP|NFQWS_EXTRA_ARGS|NFQWS_ARGS_IPSET|ISP_INTERFACE|TCP_PORTS|MODE_FILTER)=' "$f" 2>/dev/null)
  [ "${n:-0}" -ge 2 ]
}

import_safe_name() {
  # strip only shell/path-dangerous bytes; they are single-byte ASCII, so
  # multibyte names (Cyrillic etc.) survive
  printf '%s' "$1" | tr -d '/\\`$"'"'" | tr -d '\n\r\t' | sed -e 's/^[[:space:].]*//' -e 's/[[:space:]]*$//' | cut -c1-200
}

list_imports() {
  local f
  for f in "$IMPORTS_DIR"/*.conf; do
    [ -f "$f" ] || continue
    basename "$f" .conf
  done | sort
}

# Keys defining the bypass itself; the rest are module settings, identical for
# all strategies and taken from the live config on switch (see USER_KEYS).
STRATEGY_KEYS="NFQWS_BASE_ARGS NFQWS_ARGS NFQWS_ARGS_QUIC NFQWS_ARGS_UDP NFQWS_ARGS_IPSET NFQWS_ARGS_CUSTOM"

# Unsupported long options in a file, one per line, checked against the binary
# (option names are strings in it); if the binary isn't nfqws2 (no "lua-desync"),
# nothing is stripped.
unsupported_opts() { # <file>
  local n
  if ! grep -qF lua-desync "$NFQWS_BIN" 2>/dev/null || ! grep -qF filter-tcp "$NFQWS_BIN" 2>/dev/null; then
    return 0
  fi
  grep -v '^[[:space:]]*#' "$1" 2>/dev/null | grep -oE -e '(^|[[:space:]"])--[A-Za-z0-9][A-Za-z0-9-]*' | sed 's/^.*--//' | sort -u |
  while IFS= read -r n; do
    ! grep -qF -e "$n" "$NFQWS_BIN" 2>/dev/null && echo "$n"
  done
}

# Remove listed --name[=value] options from a config, merging orphaned quotes and
# line continuations so the file looks as if the option was never there.
strip_opts() { # <space-separated names>  stdin -> stdout
  awk -v bad=" $1 " '
    function emit(l) { if (have) print prev; prev = l; have = 1 }
    {
      s = $0; out = ""; cut = 0
      while (match(s, /(^|[[:space:]"])--[A-Za-z0-9][A-Za-z0-9-]*(=[^[:space:]"]*)?/)) {
        tok = substr(s, RSTART, RLENGTH); lead = ""
        if (substr(tok, 1, 2) != "--") { lead = substr(tok, 1, 1); tok = substr(tok, 2) }
        name = substr(tok, 3); sub(/=.*/, "", name)
        pre = substr(s, 1, RSTART - 1); s = substr(s, RSTART + RLENGTH)
        if (index(bad, " " name " ")) {
          cut = 1
          # no space needed before the option if one follows it
          if (lead ~ /[[:space:]]/ && s ~ /^[[:space:]]/) lead = ""
          out = out pre lead
        } else out = out pre lead tok
      }
      out = out s
      if (!cut) {
        if (join) { sub(/^[[:space:]]+/, "", out); out = held out; join = 0 }
        emit(out); next
      }
      sub(/[[:space:]]+$/, "", out); sub(/[[:space:]]+"/, "\"", out)
      if (join) { sub(/^[[:space:]]+/, "", out); out = held out; join = 0 }
      if (out ~ /^[[:space:]]*$/) next
      if (out ~ /^[[:space:]]*"$/ && have) { prev = prev "\""; next }
      if (out ~ /="$/) { held = out; join = 1; next }
      emit(out)
    }
    END { if (join) emit(held); if (have) print prev }'
}

# Convert an imported keenetic config into strategy format: defaults/nfqws2.conf
# skeleton, only STRATEGY_KEYS and their own variables from the import, paths
# rewritten, unsupported options stripped. A missing key stays empty, not
# inherited. Idempotent.
normalize_import() { # <import file> -> stdout
  local src="$1" clean="$STATE_DIR/import_norm.$$"
  [ -f "$src" ] || return 1
  tr -d '\r' < "$src" | rewrite_keenetic_paths refs > "$clean"
  local bad
  bad=$(unsupported_opts "$clean" | tr '\n' ' ')
  if [ -n "$bad" ]; then strip_opts "$bad" < "$clean" > "$clean.s" && mv -f "$clean.s" "$clean"; fi
  awk -v skeys=" $STRATEGY_KEYS " -v tpl="$MODDIR/defaults/nfqws2.conf" '
    function quotes(str,   t) { t = str; return gsub(/"/, "", t) }
    function keyof(line) { return match(line, /^[A-Za-z_][A-Za-z0-9_]*=/) ? substr(line, 1, RLENGTH - 1) : "" }
    # read file into KEY=blocks (values may span lines)
    function load(file, blk, ord,   line, k, cur, inval, n) {
      n = 0; inval = 0; cur = ""
      while ((getline line < file) > 0) {
        if (inval) { blk[cur] = blk[cur] "\n" line; if (quotes(line) % 2 == 1) inval = 0; continue }
        k = keyof(line)
        if (k == "") { if (file == tpl) { ord[++n] = "\001" line } continue }
        cur = k; blk[k] = line; ord[++n] = k
        if (quotes(line) % 2 == 1) inval = 1
      }
      close(file)
      return n
    }
    BEGIN {
      ni = load(ARGV[1], imp, iord)
      nt = load(tpl, tblk, tord)
      for (i = 1; i <= nt; i++) if (substr(tord[i], 1, 1) != "\001") intpl[tord[i]] = 1
      skip["ISP_INTERFACE"]; skip["USER"]; skip["POLICY_NAME"]; skip["POLICY_EXCLUDE"]; skip["LOG_DEBUG_PATH"]
      first = 1
      for (i = 1; i <= nt; i++) {
        k = tord[i]
        if (substr(k, 1, 1) == "\001") { print substr(k, 2); continue }
        if (index(skeys, " " k " ")) {
          # own variables of the import must precede bypass keys using them
          if (first) {
            for (j = 1; j <= ni; j++) { e = iord[j]
              if (!(e in intpl) && !(e in skip) && !(e in done)) { print imp[e]; print ""; done[e] = 1 } }
            first = 0
          }
          print ((k in imp) ? imp[k] : k "=\"\"")
        } else {
          print tblk[k]
        }
      }
      exit
    }' "$clean"
  rm -f "$clean"
}

# Import preview for the editor: strategy + settings from the live config
render_import_merged() {
  local raw="$STATE_DIR/import_prev.$$"
  normalize_import "$1" > "$raw" || { rm -f "$raw"; return 1; }
  if [ -f "$CONFFILE" ]; then merge_user_keys "$raw" "$CONFFILE"; else cat "$raw"; fi
  rm -f "$raw"
}

# ---------------------------------------------------------------- service output language
# WebUI-shown content strings follow NFQWS_LANG; service logs stay Russian.
M() { if [ "$NFQWS_LANG" = "en" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# ---------------------------------------------------------------- status in module.prop
# Managers (Magisk, KernelSU, APatch) show description in the module list,
# so write live state there following the bindhosts standard:
# status: <state> <emoji> | <key>: <value> <emoji> | ...
# Flash wear protection: skip disk writes if description line is already identical.
# cat > (not mv) keeps module.prop inode, owner and mode.
current_mode() {
  awk '/^NFQWS_EXTRA_ARGS=/ { if (match($0, /MODE_[A-Z]*/)) print tolower(substr($0, RSTART + 5, RLENGTH - 5)); exit }' "$CONFFILE" 2>/dev/null
}
update_description() { # running | stopped | paused <reason> | failed <msg> | disabled | ready
  local prop="$MODDIR/module.prop" d strat strat_icon mode tmp cur err
  if [ ! -f "$prop" ] || [ ! -w "$prop" ]; then return 0; fi
  case "$1" in
    running)
      strat=$(cat "$ACTIVE_FILE" 2>/dev/null); strat="${strat#imp:}"
      [ -n "$strat" ] || strat="default"
      if [ "$strat" = "smart" ] || smart_active 2>/dev/null; then
        strat_icon="🧠"
      else
        strat_icon="🎯"
      fi
      mode=$(current_mode)
      [ -n "$mode" ] || mode="auto"
      d="status: active ✅ | strategy: $strat $strat_icon | mode: $mode 🌐"
      ;;
    paused)
      case "$2" in
        @vpn|vpn|VPN) d="status: paused ⏸️ | VPN 🛡️" ;;
        @wl)          d="status: paused ⏸️ | Whitelist ⚪" ;;
        "")           d="status: paused ⏸️" ;;
        *)            d="status: paused ⏸️ | Wi-Fi: $2 📶" ;;
      esac
      ;;
    failed)
      err="${2:-startup error}"
      err=$(printf '%s' "$err" | tr '\\' '/' | tr '\n\r' ' ' | sed -e 's/^[Ee]rror: //' -e 's/^[Ee]rror //' -e 's/^[ ]*//' -e 's/[ ]*$//')
      err=$(printf '%s' "$err" | cut -c 1-50)
      d="status: failed ❌ | $err"
      ;;
    disabled)
      d="status: disabled ❌"
      ;;
    ready)
      d="status: ready 🚀"
      ;;
    stopped)
      d="status: stopped ⛔"
      ;;
    *)
      d="status: stopped ⛔"
      ;;
  esac

  # Flash wear protection: skip disk writes if description line is already identical
  cur=$(grep "^description=" "$prop" 2>/dev/null | tr -d '\r')
  d=$(printf '%s' "$d" | tr -d '\r\n')
  [ "$cur" = "description=$d" ] && return 0

  tmp="$STATE_DIR/module.prop.$$"
  [ -d "$STATE_DIR" ] || tmp="$prop.tmp.$$"
  if NFQWS_DESC="$d" awk 'BEGIN { d = ENVIRON["NFQWS_DESC"]; done = 0 } /^description=/ { print "description=" d; done = 1; next } { print }
    END { if (!done) print "description=" d }' "$prop" > "$tmp" 2>/dev/null; then
    cat "$tmp" > "$prop"
  fi
  rm -f "$tmp"
  return 0
}

# ---------------------------------------------------------------- strategies
# Built-in strategies ship in the module; a user edit under the same name in
# $USER_STRATEGIES_DIR overrides it. Reset = delete that copy.
# Imported configs are selectable as "imp:<name>".
get_current_strategy() {
  local s
  s=$(head -n1 "$ACTIVE_FILE" 2>/dev/null | tr -d '\r\n')
  if [ -n "$s" ]; then
    printf '%s\n' "$s"
  else
    echo "default"
  fi
}
strategy_name_ok() {
  case "$1" in ''|*/*|*'`'*|*'$'*|*'"'*|*\'*|*'\'*|.*) return 1 ;; esac
  return 0
}
strategy_builtin_file() { [ -f "$STRATEGIES_DIR/$1.conf" ] && printf '%s' "$STRATEGIES_DIR/$1.conf"; }
strategy_file() { # effective strategy file: user edit first, else built-in
  case "$1" in
    imp:*) [ -f "$IMPORTS_DIR/${1#imp:}.conf" ] && printf '%s' "$IMPORTS_DIR/${1#imp:}.conf" ;;
    *) if [ -f "$USER_STRATEGIES_DIR/$1.conf" ]; then printf '%s' "$USER_STRATEGIES_DIR/$1.conf"
       else strategy_builtin_file "$1"; fi ;;
  esac
}
# 0: built-in strategy was edited and differs from the original
strategy_modified() {
  local b
  b=$(strategy_builtin_file "$1") || return 1
  [ -f "$USER_STRATEGIES_DIR/$1.conf" ] || return 1
  ! cmp -s "$b" "$USER_STRATEGIES_DIR/$1.conf"
}

# Strategy config as set-strategy writes it, before carrying over user settings.
render_strategy() {
  local f
  case "$1" in
    ''|default) cat "$MODDIR/defaults/nfqws2.conf" ;;
    imp:*) f=$(strategy_file "$1") || return 1; normalize_import "$f" ;;
    *) f=$(strategy_file "$1") || return 1
       rewrite_keenetic_paths < "$f" \
         | sed -e 's#^[[:space:]]*ISP_INTERFACE=.*#ISP_INTERFACE=""#' \
               -e 's#^[[:space:]]*USER=.*#NFQWS_USER=root#' ;;
  esac
}

# Module settings (same across strategies) are carried over whole from the live
# config on strategy change/reset. NFQWS_EXTRA_ARGS only for standard $MODE_* refs.
USER_KEYS="META_QUIC_REJECT CALLS_BYPASS TCP_MSS_CLAMP FILTER_TTL_ICMP IPV6_ENABLED TCP_PORTS UDP_PORTS NFQUEUE_NUM PKT_LIMIT_OUT PKT_LIMIT_IN BLOCK_QUIC NAT_FIX APP_MODE AUTOSTART WATCHDOG NFQWS_USER LOG_LEVEL LOG_MAX_KB WAKELOCK HOME_WIFI ENABLE_HOTSPOT NET_STRATEGY VPN_PAUSE AUTO_PORTS WL_PAUSE SMART_LEARN CPU_AFFINITY NFQWS_EXTRA_ARGS"
merge_user_keys() { # <generated config> <settings source config>  -> stdout
  awk -v keys=" $USER_KEYS " -v src="$2" '
    function quotes(str,   t) { t = str; return gsub(/"/, "", t) }
    function keyof(line) { return match(line, /^[A-Za-z_][A-Za-z0-9_]*=/) ? substr(line, 1, RLENGTH - 1) : "" }
    BEGIN {
      while ((getline line < src) > 0) {
        k = keyof(line)
        if (k == "" || !index(keys, " " k " ") || quotes(line) % 2 == 1 || (k in keep)) continue
        if (k != "NFQWS_EXTRA_ARGS" || line ~ /^NFQWS_EXTRA_ARGS="?\$MODE_(LIST|AUTO|ALL)"?[ \t]*$/) keep[k] = line
      }
      close(src)
    }
    skip { if (quotes($0) % 2 == 1) skip = 0; next }
    {
      k = keyof($0)
      if (k != "" && (k in keep) && !(k in done)) {
        print keep[k]; done[k] = 1
        if (quotes($0) % 2 == 1) skip = 1
        next
      }
      print
    }
    END {
      hdr = 0
      for (k in keep) {
        if (!(k in done)) {
          if (!hdr) { print ""; hdr = 1 }
          print keep[k]
        }
      }
    }' "$1"
}

# ---------------------------------------------------------------- home Wi-Fi
# Current SSID, rc 1 if not on Wi-Fi. cmd wifi needs Android 11; dumpsys is the fallback.
current_ssid() {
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

route_interface() {
  local dev
  dev=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
  if [ -z "$dev" ]; then
    dev=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
  fi
  printf '%s' "$dev"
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
vpn_active() {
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
