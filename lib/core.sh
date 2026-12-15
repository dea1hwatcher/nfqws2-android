#!/system/bin/sh
# lib/core.sh — core
# Paths and constants, logging, file and list helpers, pid and process
# helpers, sleep/charge/night bookkeeping, output language and status text.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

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

# AOSP awk 20121220 (Android 9) segfaults on unary '!' (e.g. !/re/, !seen[$0]++),
# and Android 8 may omit /system/bin/awk altogether; wrap with BusyBox when needed.
_AWK_BB=""
_init_awk_fallback() {
  local b _awk_key _awk_cf="$STATE_DIR/awk_bin" _ck _cb
  _AWK_FALLBACK_DONE=1
  _awk_key="${PATH:-}:${NFQWS_BUSYBOX:-}"
  if [ -f "$_awk_cf" ]; then
    IFS='|' read -r _ck _cb < "$_awk_cf" 2>/dev/null
    if [ "$_ck" = "$_awk_key" ]; then
      if [ -z "$_cb" ]; then
        return 0
      elif [ -x "$_cb" ]; then
        _AWK_BB="$_cb"
        awk() { "$_AWK_BB" awk "$@"; }
        return 0
      fi
    fi
  fi
  if (command awk '!/y/' <<'EOF'
x
EOF
  ) >/dev/null 2>&1; then
    if [ -d "$STATE_DIR" ]; then
      printf '%s|\n' "$_awk_key" > "$_awk_cf.tmp.$$" 2>/dev/null
      if [ -s "$_awk_cf.tmp.$$" ]; then
        mv -f "$_awk_cf.tmp.$$" "$_awk_cf" 2>/dev/null
      else
        rm -f "$_awk_cf.tmp.$$" 2>/dev/null
      fi
    fi
    return 0
  fi
  for b in "${NFQWS_BUSYBOX:-}" /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox "$(command -v busybox 2>/dev/null)"; do
    if [ -z "$b" ] || [ ! -x "$b" ]; then continue; fi
    if ("$b" awk '!/y/' <<'EOF'
x
EOF
    ) >/dev/null 2>&1; then
      _AWK_BB="$b"
      awk() { "$_AWK_BB" awk "$@"; }
      if [ -d "$STATE_DIR" ]; then
        printf '%s|%s\n' "$_awk_key" "$b" > "$_awk_cf.tmp.$$" 2>/dev/null
        if [ -s "$_awk_cf.tmp.$$" ]; then
          mv -f "$_awk_cf.tmp.$$" "$_awk_cf" 2>/dev/null
        else
          rm -f "$_awk_cf.tmp.$$" 2>/dev/null
        fi
      fi
      return 0
    fi
  done
  return 0
}
if [ -z "${_AWK_FALLBACK_DONE:-}" ]; then
  _init_awk_fallback
fi

CNT_OUT_MASK=0x0f000000
CNT_OUT_STEP=16777216
CNT_IN_MASK=0x000f0000   # bits 16-19, apart from out counter (24-27) and MARK_* (28-30)
CNT_IN_STEP=65536        # 1<<16

# dirs usually exist; builtin test avoids forking mkdir (sourced on every nfqws2-ctl call)
if [ ! -d "$LISTS_DIR" ] || [ ! -d "$STATE_DIR" ] || [ ! -d "$LOG_DIR" ] || [ ! -d "$USER_STRATEGIES_DIR" ] || [ ! -d "$NET_STRATEGIES_DIR" ]; then
  mkdir -p "$LISTS_DIR" "$STATE_DIR" "$LOG_DIR" "$USER_STRATEGIES_DIR" "$NET_STRATEGIES_DIR" 2>/dev/null
fi

log_msg() {
  local line="[$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)] $*"
  echo "$line"
  echo "$line" >> "$SERVICE_LOG" 2>/dev/null
  if command -v log >/dev/null 2>&1; then
    log -t nfqws "$*" 2>/dev/null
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
_pid_is_zombie() { # <pid> -> 0 when /proc/<pid>/status reports State: Z
  local stf="${PROC_ROOT:-/proc}/$1/status"
  [ -r "$stf" ] || return 1
  awk '/^State:/ { found = ($2 ~ /^Z/) ? 1 : 0; exit } END { exit !found }' "$stf" 2>/dev/null
}

pid_is_ours() { # <pid>
  local pid="$1"
  local pr="${PROC_ROOT:-/proc}"
  local bin exe argv
  if _pid_is_zombie "$pid"; then return 1; fi
  [ -r "$pr/$pid/cmdline" ] || return 0
  bin=$(readlink -f "$NFQWS_BIN" 2>/dev/null)
  [ -n "$bin" ] || return 0
  exe=$(readlink "$pr/$pid/exe" 2>/dev/null)
  case "$exe" in *" (deleted)") exe="${exe% (deleted)}" ;; esac
  argv=$(tr '\0' ' ' < "$pr/$pid/cmdline" 2>/dev/null)
  case "$exe" in "$bin") return 0 ;; esac
  case " $argv " in *" $bin "*) return 0 ;; esac
  return 1
}

# PIDs of our main nfqws2 daemon (excludes foreign daemons and parallel bench slots)
our_pids() {
  command -v pidof >/dev/null 2>&1 || return 0
  local pr="${PROC_ROOT:-/proc}"
  local p bin argv exe
  bin=$(readlink -f "$NFQWS_BIN" 2>/dev/null)
  [ -n "$bin" ] || return 0
  for p in $(pidof nfqws2 2>/dev/null); do
    if _pid_is_zombie "$p"; then continue; fi
    [ -r "$pr/$p/cmdline" ] || continue
    argv=$(tr '\0' ' ' < "$pr/$p/cmdline" 2>/dev/null)
    case "$argv" in
      *bench_slot.*) continue ;;
    esac
    exe=$(readlink "$pr/$p/exe" 2>/dev/null)
    case "$exe" in *" (deleted)") exe="${exe% (deleted)}" ;; esac
    case "$exe" in
      "$bin") printf '%s\n' "$p" ;;
      *)
        case " $argv " in
          *" $bin "*) printf '%s\n' "$p" ;;
        esac
        ;;
    esac
  done
}

# Lists must end with a newline: nfqws2 appends learned domains as "domain\n",
# preventing line joining if the trailing newline was missing.
ensure_eol() {
  [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ] && printf '\n' >> "$1"
  return 0
}

rand_hex() {
  od -An -N2 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || echo "$$"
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
  [ $# -eq 0 ] && return 0
  local f sigs="" sigs_nl="" grep_out="" res="" cache_file="$LIST_COUNTS_CACHE"
  local nl="
"
  local uniq_files="" seen="|"
  for f; do
    if [ -f "$f" ]; then
      case "$seen" in
        *"|$f|"*) ;;
        *) seen="$seen$f|"
           uniq_files="$uniq_files${uniq_files:+$nl}$f" ;;
      esac
    fi
  done
  local miss_files="" hit_lines="" new_entries=""
  if [ -n "$uniq_files" ]; then
    sigs=$(IFS="$nl"; set -f; stat -c '%n|%Y|%s' $uniq_files 2>/dev/null)
    if [ -n "$sigs" ]; then
      sigs_nl="$nl$sigs"
      local awk_res kind fn fv _unused
      awk_res=$(printf '%s\n' "$sigs" | awk -F'|' -v cf="$cache_file" '
        BEGIN {
          if (cf != "") {
            while ((getline line < cf) > 0) {
              n = split(line, a, "|")
              if (n >= 4) cache[a[1]] = a[2] "|" a[3] "|" a[4]
            }
            close(cf)
          }
        }
        NF >= 3 {
          f = $1; s = $2 "|" $3
          if ((f in cache) && split(cache[f], c, "|") == 3 && (c[1] "|" c[2]) == s) {
            print "H|" f "|" c[3]
          } else {
            print "M|" f "|" s
          }
        }
      ' 2>/dev/null)
      while IFS='|' read -r kind fn fv _unused; do
        if [ "$kind" = "H" ]; then
          hit_lines="$hit_lines$fn=$fv$nl"
        elif [ "$kind" = "M" ]; then
          miss_files="$miss_files${miss_files:+$nl}$fn"
        fi
      done <<EOF
$awk_res
EOF
    else
      miss_files="$uniq_files"
    fi
  fi
  if [ -n "$miss_files" ]; then
    grep_out=$(IFS="$nl"; set -f; grep -cv -e '^[[:space:]]*$' -e '^[[:space:]]*#' $miss_files /dev/null 2>/dev/null)
    grep_out="$nl$grep_out"
    local mf mc msig
    while IFS= read -r mf; do
      [ -n "$mf" ] || continue
      mc=0
      case "$grep_out" in *"$nl$mf:"*) mc="${grep_out#*"$nl$mf:"}"; mc="${mc%%[!0-9]*}" ;; esac
      mc="${mc:-0}"
      hit_lines="$hit_lines$mf=$mc$nl"
      if [ -n "$sigs_nl" ]; then
        case "$sigs_nl" in *"$nl$mf|"*) msig="${sigs_nl#*"$nl$mf|"}"; msig="${msig%%"$nl"*}" ;; *) msig="" ;; esac
        if [ -n "$msig" ]; then
          new_entries="$new_entries$mf|$msig|$mc$nl"
        fi
      fi
    done <<EOF
$miss_files
EOF
    if [ -n "$new_entries" ]; then
      mkdir -p "$STATE_DIR" 2>/dev/null
      if [ -f "$cache_file" ]; then
        awk -F'|' -v upd="$new_entries" '
          BEGIN {
            n = split(upd, lines, "\n")
            for (i = 1; i <= n; i++) {
              if (lines[i] == "") continue
              split(lines[i], a, "|")
              seen[a[1]] = lines[i]
            }
          }
          ($1 in seen) { next }
          $0 != "" { print }
          END { for (k in seen) print seen[k] }
        ' "$cache_file" > "$cache_file.tmp.$$" 2>/dev/null
      else
        printf '%s' "$new_entries" > "$cache_file.tmp.$$" 2>/dev/null
      fi
      if [ -s "$cache_file.tmp.$$" ] && mv -f "$cache_file.tmp.$$" "$cache_file" 2>/dev/null; then
        :
      else
        rm -f "$cache_file.tmp.$$" 2>/dev/null
      fi
    fi
  fi
  local hit_nl="$nl$hit_lines" c
  for f; do
    c=0
    if [ -f "$f" ]; then
      case "$hit_nl" in
        *"$nl$f="*) c="${hit_nl#*"$nl$f="}"; c="${c%%"$nl"*}" ;;
      esac
      case "$c" in ''|*[!0-9]*) c=0 ;; esac
    fi
    res="$res${res:+ }$c"
  done
  printf '%s' "$res"
}

app_uid_count() {
  local n
  [ -f "$APP_UIDS_FILE" ] || { printf 0; return; }
  n=$(awk -F',' '{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+$/) c++ } END { printf "%d", c }' "$APP_UIDS_FILE" 2>/dev/null)
  printf '%s' "${n:-0}"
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
# Принято и отдано всеми интерфейсами, кроме lo и служебных, — в КБ (в КБ —
# потому что арифметика mksh 32-битная, а счётчики байт её переполняют)
net_kbytes() {
  awk 'NR > 2 { sub(/^ */, ""); i = index($0, ":"); n = substr($0, 1, i - 1); if (n == "lo" || n ~ /^(dummy|ifb)/) next
    split(substr($0, i + 1), f, " "); s += f[1] + f[9] } END { printf "%d\n", s / 1024 }' /proc/net/dev 2>/dev/null
}

has_ip() {
  if [ -n "${NFQWS_IP_BIN+x}" ]; then
    [ -n "$NFQWS_IP_BIN" ] && [ -x "$NFQWS_IP_BIN" ]
    return $?
  fi
  command -v ip >/dev/null 2>&1
}

# ---------------------------------------------------------------- service output language
# WebUI-shown content strings follow NFQWS_LANG; service logs stay Russian.
M() { if [ "$NFQWS_LANG" = "en" ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

# Print one string without handing it to an external command.
# Android's /system/bin/sh is mksh, and its printf is the toybox binary at
# /system/bin/printf: one argv element above MAX_ARG_STRLEN (128 KiB) fails with
# E2BIG — "printf: Argument list too long". The whole argument set of smart.conf
# is ~134 KiB, so dumping $args or one of its parts has to stay inside the
# shell. mksh has a `print` builtin for that; in dash, bash and busybox ash
# printf itself is built in, so nothing leaves the process either way.
print_safe() { # <string>
  if [ -n "${KSH_VERSION:-}" ]; then
    print -r -- "$1"
  else
    printf '%s\n' "$1"
  fi
}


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
