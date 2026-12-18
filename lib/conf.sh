#!/system/bin/sh
# lib/conf.sh — conf
# Config defaults, validation and rendering, nfqws2 argument assembly,
# strategies, imports and working snapshots.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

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

# The config is sourced as shell, so validation must guarantee that the file is
# nothing but assignments: comments and blank lines, then KEY=value where the
# value is a quoted string (may span lines) or a bare word without shell
# metacharacters. Anything else would turn an imported or restored file into
# code running as root.
validate_conf() {
  awk '
    BEGIN {
      split("PATH IFS ENV BASH_ENV SHELLOPTS BASHOPTS GLOBIGNORE CDPATH FIGNORE PROMPT_COMMAND TMPDIR HOME PS1 PS2 PS3 PS4 CONFDIR MODDIR STATE_DIR LOG_DIR LISTS_DIR STRATEGIES_DIR USER_STRATEGIES_DIR IMPORTS_DIR BLOBS_DIR LUA_DIR NFQWS_BIN PIDFILE WD_PIDFILE WN_PIDFILE WL_PIDFILE SK_PIDFILE ARGS_FILE ACTIVE_FILE HOME_FILE FW_SIG_FILE SERVICE_LOG NFQWS_LOG SNAPSHOT_DIR IPT_CAP_CACHE LIST_COUNTS_CACHE FW_RESTORE_DIR LISTS_PENDING_DIR NET_STRATEGIES_DIR SMART_DIR SUSFS_BIN KSUD_BIN HELPER_BIN NFQWS_BACKUP_DIR MOCKBIN MOCK_DIR PROC_ROOT PROC_NET_ROOT PROC_SYS_ROOT SYS_POWER_ROOT NFQWS_IP_BIN NFQWS_SU_BIN NFQWS_CMD_BIN PROBE_NO_PQ NFQWS_IPT_CAP_CACHE NFQWS_FW_CAP_SALT", _bad, " ")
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
      tline = line
      gsub(/\t/, "", tline)
      if (tline ~ /[[:cntrl:]]/) fail("control character is forbidden")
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
  local _act="" want have tmp="$STATE_DIR/smart_sync.$$"
  : "${SMART_CONF_VER:-}"
  [ -f "$ACTIVE_FILE" ] && read -r _act < "$ACTIVE_FILE" 2>/dev/null
  case "$_act" in smart|"smart$(printf '\r')") ;; *) return 0 ;; esac
  [ -f "$USER_STRATEGIES_DIR/smart.conf" ] && return 0
  [ -f "$CONFFILE" ] || return 0
  want=$(awk -F= '/^SMART_CONF_VER=/ { v=$2; gsub(/["'\'' \r\t]/, "", v); print v; exit }' "$STRATEGIES_DIR/smart.conf" 2>/dev/null)
  have=$(awk -F= '/^SMART_CONF_VER=/ { v=$2; gsub(/["'\'' \r\t]/, "", v); print v; exit }' "$CONFFILE" 2>/dev/null)
  if [ -z "$want" ] || [ "$want" = "$have" ]; then return 0; fi
  sh -n "$CONFFILE" >/dev/null 2>&1 || return 0
  if render_strategy smart > "$tmp.raw" 2>/dev/null && [ -s "$tmp.raw" ] &&
     merge_user_keys "$tmp.raw" "$CONFFILE" > "$tmp" && validate_conf "$tmp" >/dev/null 2>&1; then
    cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
    mv -f "$tmp" "$CONFFILE" && chmod 0644 "$CONFFILE"
    log_msg "Smart mode: config updated to layout $want"
  fi
  rm -f "$tmp" "$tmp.raw"
}

_conf_fast_sig() {
  local cs="" sver=""
  [ -f "$CONFFILE" ] || return 1
  cs=$(cksum "$CONFFILE" 2>/dev/null)
  if [ -z "$cs" ]; then
    cs=$(stat -c '%Y|%s' "$CONFFILE" 2>/dev/null)
  fi
  [ -n "$cs" ] || return 1
  if [ -f "$STRATEGIES_DIR/smart.conf" ]; then
    sver=$(stat -c '%Y|%s' "$STRATEGIES_DIR/smart.conf" 2>/dev/null)
  fi
  printf '%s|%s\n' "$cs" "$sver"
}

load_conf() {
  sync_lists_and_blobs
  if [ ! -f "$CONFFILE" ]; then
    cp -f "$MODDIR/defaults/nfqws2.conf" "$CONFFILE" 2>/dev/null
  fi
  local err
  err=$(validate_conf "$CONFFILE" 2>&1) || {
    rm -f "$STATE_DIR/conf_ok.sig" 2>/dev/null
    log_msg "Config $CONFFILE contains errors: $err"
    . "$MODDIR/defaults/nfqws2.conf"
    set_defaults
    return 1
  }
  smart_conf_sync
  . "$CONFFILE"
  set_defaults
  if [ -d "$STATE_DIR" ]; then
    local sig
    sig=$(_conf_fast_sig 2>/dev/null)
    if [ -n "$sig" ]; then
      printf '%s\n' "$sig" > "$STATE_DIR/conf_ok.sig.tmp.$$" 2>/dev/null
      if [ -s "$STATE_DIR/conf_ok.sig.tmp.$$" ]; then
        mv -f "$STATE_DIR/conf_ok.sig.tmp.$$" "$STATE_DIR/conf_ok.sig" 2>/dev/null
      else
        rm -f "$STATE_DIR/conf_ok.sig.tmp.$$" 2>/dev/null
      fi
    fi
  fi
  return 0
}

load_conf_fast() {
  local want have=""
  if [ -d "$LISTS_DIR" ] && [ -d "$LOG_DIR" ] && [ -d "$STATE_DIR" ] &&
     [ -f "$CONFFILE" ] && [ -f "$STATE_DIR/conf_ok.sig" ]; then
    want=$(_conf_fast_sig 2>/dev/null)
    IFS= read -r have < "$STATE_DIR/conf_ok.sig" 2>/dev/null
    if [ -n "$want" ] && [ "$have" = "$want" ]; then
      . "$CONFFILE"
      set_defaults
      return 0
    fi
  fi
  load_conf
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
# write files may only point at trusted paths:
#   --lua-init/--lua-exec  only inside the module (module.prop dir);
#   --debug                only inside the log directory;
#   --pidfile              only inside the state directory.
# A restored archive may write CONFDIR lists, so anything under CONFDIR must not
# be loadable as Lua. Values are read from a sourced copy, so $LUA_DIR and
# keenetic paths are already resolved.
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
    print_safe "$NFQWS_BASE_ARGS"
    print_safe "$NFQWS_ARGS"
    print_safe "$NFQWS_ARGS_QUIC"
    print_safe "$NFQWS_ARGS_UDP"
    print_safe "$NFQWS_ARGS_IPSET"
    print_safe "$NFQWS_ARGS_CUSTOM"
    print_safe "$NFQWS_EXTRA_ARGS"
  ) || return 1
  print_safe "$args" | awk -v modroot="$MODDIR/" -v logroot="$LOG_DIR/" -v stroot="$STATE_DIR/" '
    function under(p, base) { return substr(p, 1, length(base)) == base }
    BEGIN { bad = 0 }
    {
      for (i = 1; i <= NF; i++) {
        tok = $i
        flag = ""; raw = ""; p = ""
        if (match(tok, /^--(lua-init|lua-exec|debug|pidfile)=/)) {
          flag = substr(tok, 3, RLENGTH - 3)
          raw = substr(tok, RLENGTH + 1)
        } else if (tok ~ /^--(lua-init|lua-exec|debug|pidfile)$/) {
          flag = substr(tok, 3)
          if (i < NF) { raw = $(++i) } else { print tok; bad = 1; continue }
        } else {
          continue
        }
        # lua-init and lua-exec must reference a @file inside the module dir (reject inline Lua execution)
        if (flag == "lua-init" || flag == "lua-exec") {
          if (substr(raw, 1, 1) != "@") { print raw; bad = 1; continue }
          p = substr(raw, 2)
        } else {
          p = raw
          sub(/^@/, "", p)
        }
        ok = 0
        if (p != "" && p !~ /\.\./) {
          if (flag == "debug") { if (under(p, logroot)) ok = 1 }
          else if (flag == "pidfile") { if (under(p, stroot)) ok = 1 }
          else if (under(p, modroot)) ok = 1
        }
        if (!ok) { print p; bad = 1 }
      }
    }
    END { exit bad }'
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
  [ -n "$1" ] || return 0
  print_safe "$1" \
    | sed -e 's/^[[:space:]]*#.*$//' -e 's/\\//g' \
    | awk '{ for (i=1; i<=NF; i++) printf "%s ", $i } END { print "" }' \
    | rewrite_keenetic_paths \
    | sed -e 's/  */ /g; s/^ //; s/ $//'
}

# Calls bypass profile with Meta and Telegram networks interpolated
calls_args() {
  local m t
  m=$(printf '%s' "$META_NET4 $META_NET6" | tr ' ' ',')
  t=$(printf '%s' "$TG_NET4 $TG_NET6" | tr ' ' ',')
  norm_args "$(sed -e "s#@META@#$m#g" -e "s#@TG@#$t#g" "$MODDIR/defaults/calls-bypass.conf")"
}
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
  case "$try" in *[!0-9]*) try="" ;; esac
  now=$(date +%s 2>/dev/null)
  : "${now:=0}"
  if [ -n "$try" ]; then
    if [ $(( now - try )) -lt 3600 ]; then return 1; fi
  fi
  [ -s "$DPI_TTL_FILE" ] || return 0
  read -r n _ _ t < "$DPI_TTL_FILE"
  case "$t" in ''|*[!0-9]*) t=0 ;; esac
  if [ "$n" != "$net" ]; then return 0; fi
  if [ $(( now - t )) -ge "$DPI_TTL_EVERY" ]; then return 0; fi
  return 1
}
# Windows / hotspot clients often omit TCP Timestamps (TCP_KIND_TS), leaving
# tcp_ts=/tcp_ts_up fakes unfooled. When ENABLE_HOTSPOT=1, inject fool-nots.lua
# and attach :fool=fool_nots (or :fool=fool_nots_ack when :badsum is present)
# onto compatible desync steps lacking tcp_seq= and custom :fool=.
hotspot_fool_inject() {
  if [ "$ENABLE_HOTSPOT" != "1" ]; then
    cat
    return 0
  fi
  awk -v lua_dir="$LUA_DIR" '
    {
      has_init = 0
      lastinit = 0
      firstdesync = 0
      changed = 0
      for (i = 1; i <= NF; i++) {
        tok = $i
        if (tok ~ /^--lua-init=/) {
          lastinit = i
          if (index(tok, "fool-nots.lua") > 0) has_init = 1
        }
        if (tok ~ /^--lua-desync=/ && firstdesync == 0) firstdesync = i
        if (tok ~ /^--lua-desync=(fake|hostfakesplit|hostfakesplit_alt|fakedsplit|fakeddisorder):/ &&
            tok ~ /:(tcp_ts=|tcp_ts_up(:|$))/ &&
            tok !~ /:(tcp_seq=|fool=)/) {
          if (tok ~ /:badsum(:|$)/) {
            $i = tok ":fool=fool_nots_ack"
          } else {
            $i = tok ":fool=fool_nots"
          }
          changed = 1
        }
      }
      if (changed == 0) {
        print
        next
      }
      ins = "--lua-init=@" lua_dir "/fool-nots.lua"
      out_n = 0
      for (i = 1; i <= NF; i++) {
        if (has_init == 0 && lastinit == 0 && i == firstdesync) {
          out[++out_n] = ins
        }
        out[++out_n] = $i
        if (has_init == 0 && i == lastinit) {
          out[++out_n] = ins
        }
      }
      for (i = 1; i <= out_n; i++) {
        printf "%s%s", out[i], (i < out_n ? " " : "\n")
      }
    }'
}

ttl_inject() {
  if [ ! -s "$DPI_TTL_FILE" ]; then
    cat
    return
  fi
  local t
  t=$(dpi_ttl)
  if [ -z "$t" ]; then
    cat
    return
  fi
  sed "s/$DPI_TTL_VARIANT/$(printf '%s' "$DPI_TTL_VARIANT" | sed "s/ip_ttl=2:ip6_ttl=2/ip_ttl=$t:ip6_ttl=$t/g")/g"
}

stat_inject() {
  if [ "${NFQWS_NO_STAT:-0}" = "1" ]; then
    cat
    return 0
  fi
  local name=""
  if [ -n "${STAT_NAME:-}" ]; then
    name="$STAT_NAME"
  elif [ -f "$ACTIVE_FILE" ]; then
    IFS= read -r name < "$ACTIVE_FILE" 2>/dev/null
    name="${name%"$(printf '\r')"}"
  fi
  case "$name" in
    '') name="default" ;;
    *[!A-Za-z0-9_.-]*)
      name=$(printf '%s' "$name" | sed 's/[^A-Za-z0-9_.-]/_/g') ;;
  esac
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
  if [ -n "$NFQWS_ARGS_IPSET" ]; then
    if [ -s "$LISTS_DIR/ipset.list" ] && awk '/^[[:space:]]*(#|$)/ { next } { found = 1; exit } END { exit !found }' "$LISTS_DIR/ipset.list" 2>/dev/null; then
      ipset=$(norm_args "$NFQWS_ARGS_IPSET")
    elif [ "${NFQWS_VALIDATE_ALL:-0}" = "1" ] && [ -f "$LISTS_DIR/ipset.list" ]; then
      ipset=$(norm_args "$NFQWS_ARGS_IPSET")
    fi
  fi

  local args="--user=$NFQWS_USER --qnum=$NFQUEUE_NUM"

  if [ -n "$ISP_INTERFACE" ]; then
    set -- $ISP_INTERFACE
    if [ $# -gt 1 ]; then
      args="$args --bind-fix4"
      [ "$IPV6_ENABLED" != "0" ] && args="$args --bind-fix6"
    fi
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

  print_safe "$args" | tr -s ' ' | lists_dedup | stat_inject | hotspot_fool_inject | ttl_inject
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
    args=$(NFQWS_VALIDATE_ALL=1 _startup_args)
    dry_run_check "$args" || exit 1
    if [ -n "$args_out" ]; then
      # Reuse runtime args without NFQWS_VALIDATE_ALL so empty ipset.list does not
      # create extra runtime profiles via SVC_ARGS_READY=1.
      args=$(_startup_args)
      print_safe "$args" > "$args_out" 2>/dev/null || true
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
  print_safe "$args" | awk -v proto="$proto" '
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

  refs=$(print_safe "$content" | _extract_at_paths 1)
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

# Only the service publishes a verified generation, under service.lock.
snapshot_recover() {
  if [ ! -d "$SNAPSHOT_DIR" ] && [ -f "$SNAPSHOT_DIR.prev/nfqws2.conf" ]; then
    mv "$SNAPSHOT_DIR.prev" "$SNAPSHOT_DIR" || return 1
  fi
}

snapshot_identity() {
  local sum name=""
  sum=$(cksum < "$CONFFILE") || return 1
  if [ -f "$ACTIVE_FILE" ]; then name=$(cksum < "$ACTIVE_FILE") || return 1; fi
  printf '%s|%s' "$sum" "$name"
}

save_working_snapshot() { # [conffile] [expected identity]
  local conf="${1:-$CONFFILE}" stage="$SNAPSHOT_DIR.new.$$" expected="${2:-}"
  local sum name=""
  [ -s "$conf" ] || return 1
  snapshot_recover || return 1
  mkdir -p "$STATE_DIR" || return 1
  mkdir "$stage" || return 1
  if ! cp -f "$conf" "$stage/nfqws2.conf" ||
     { [ -f "$ACTIVE_FILE" ] && ! cp -f "$ACTIVE_FILE" "$stage/active"; } ||
     ! date +%s > "$stage/saved_at"; then
    rm -rf "$stage"; return 1
  fi
  if [ -n "$expected" ]; then
    sum=$(cksum < "$stage/nfqws2.conf")
    if [ -f "$stage/active" ]; then name=$(cksum < "$stage/active"); fi
    if [ "$sum|$name" != "$expected" ]; then rm -rf "$stage"; return 1; fi
  fi
  if ! rm -rf "$SNAPSHOT_DIR.prev" ||
     { [ -d "$SNAPSHOT_DIR" ] && ! mv "$SNAPSHOT_DIR" "$SNAPSHOT_DIR.prev"; }; then
    rm -rf "$stage"; return 1
  fi
  if ! mv "$stage" "$SNAPSHOT_DIR"; then
    snapshot_recover; rm -rf "$stage"; return 1
  fi
  rm -rf "$SNAPSHOT_DIR.prev"
}

rollback_to_snapshot() {
  local tmp="$CONFFILE.restore.$$" active="$ACTIVE_FILE.restore.$$"
  snapshot_recover || return 1
  [ -f "$SNAPSHOT_DIR/nfqws2.conf" ] || { echo "Нет сохранённого рабочего снимка для отката" >&2; return 1; }
  if ! cp -f "$SNAPSHOT_DIR/nfqws2.conf" "$tmp" ||
     { [ -f "$SNAPSHOT_DIR/active" ] && ! cp -f "$SNAPSHOT_DIR/active" "$active"; } ||
     ! mv -f "$tmp" "$CONFFILE"; then
    rm -f "$tmp" "$active"; return 1
  fi
  if [ -f "$SNAPSHOT_DIR/active" ]; then
    mv -f "$active" "$ACTIVE_FILE" || return 1
  else
    rm -f "$ACTIVE_FILE" || return 1
  fi
  rm -f "$STATE_DIR/rollback_armed"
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
  local src="$1"
  local clean="$STATE_DIR/import_norm.$$.$(rand_hex)"
  [ -f "$src" ] || return 1
  tr -d '\r' < "$src" | rewrite_keenetic_paths refs > "$clean"
  local bad
  bad=$(unsupported_opts "$clean" | tr '\n' ' ')
  if [ -n "$bad" ]; then
    if strip_opts "$bad" < "$clean" > "$clean.s"; then
      mv -f "$clean.s" "$clean" || rm -f "$clean.s"
    else
      rm -f "$clean.s"
    fi
  fi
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
