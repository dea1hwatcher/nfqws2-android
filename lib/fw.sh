#!/system/bin/sh
# lib/fw.sh — fw
# iptables/ip6tables wrappers and capability probes, chain and rule
# construction, app filtering, Meta QUIC reject, firewall lifecycle.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

app_mode_active() {
  case "$APP_MODE" in include|exclude) return 0 ;; *) return 1 ;; esac
}

# apps.list package names -> comma-separated UIDs via pm (supports multi-user / Shelter)
resolve_app_uids() {
  local f="$CONFDIR/apps.list" PM=pm
  [ -f "$f" ] || return 0
  # WebUI/root shell may lack /system/bin in PATH
  command -v pm >/dev/null 2>&1 || PM=/system/bin/pm
  local has_pm=0
  if command -v "$PM" >/dev/null 2>&1; then has_pm=1; fi
  local SU_BIN="${NFQWS_SU_BIN:-su}"
  local CMD_BIN="${NFQWS_CMD_BIN:-cmd}"
  local has_su=0
  if ! command -v "$CMD_BIN" >/dev/null 2>&1 && [ -x /system/bin/cmd ]; then CMD_BIN=/system/bin/cmd; fi
  if command -v "$SU_BIN" >/dev/null 2>&1 && command -v "$CMD_BIN" >/dev/null 2>&1; then has_su=1; fi
  if [ "$has_pm" -eq 0 ] && [ "$has_su" -eq 0 ]; then return 0; fi
  [ -s "$f" ] || return 0

  local users="" u out
  if [ "$has_pm" -eq 1 ]; then
    users=$("$PM" list users 2>/dev/null | awk -F'[{:]' '/UserInfo/ { print $2 }')
  fi
  [ -n "$users" ] || users=0

  for u in $users; do
    case "$u" in ''|*[!0-9]*) continue ;; esac
    out=""
    if [ "$has_pm" -eq 1 ]; then
      out=$("$PM" list packages -U --user "$u" 2>/dev/null)
      if [ -z "$out" ] && [ "$u" = "0" ]; then
        out=$("$PM" list packages -U 2>/dev/null)
      fi
    fi
    if [ -z "$out" ] && [ "$has_su" -eq 1 ]; then
      out=$("$SU_BIN" -lp 2000 -c "$CMD_BIN package list packages -U --user $u" 2>/dev/null)
      if [ -z "$out" ] && [ "$u" = "0" ]; then
        out=$("$SU_BIN" -lp 2000 -c "$CMD_BIN package list packages -U" 2>/dev/null)
      fi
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

# Linux 3.18 / older MTK kernels accept `-m owner` syntax yet match every UID
# (including root=0) in mangle POSTROUTING, which bypasses everything in
# APP_MODE=exclude. Probe with an unused UID and loopback ping once per boot.
owner_postrouting_ok() {
  local CMD="${1:-iptables}"
  local cache_f="$STATE_DIR/owner_ok"
  local bid=""
  local cached=""
  local probe_uid="12345"
  local pkts=""
  local res="1"
  [ "${MOCK_OWNER_BROKEN:-0}" = "1" ] && return 1
  # Under test harness mock iptables, skip live loopback ping probe unless requested
  if [ -n "${MOCK_IPT_STORE:-}" ] && [ -z "${NFQWS_OWNER_PROBE_TEST:-}" ]; then
    return 0
  fi
  if [ -r "${PROC_SYS_ROOT:-/proc/sys}/kernel/random/boot_id" ]; then
    bid=$(cat "${PROC_SYS_ROOT:-/proc/sys}/kernel/random/boot_id" 2>/dev/null)
  fi
  [ -n "$bid" ] || bid=$(uname -r 2>/dev/null)
  [ -n "$bid" ] || bid="boot"
  if [ -f "$cache_f" ]; then
    cached=$(cat "$cache_f" 2>/dev/null)
    case "$cached" in
      "$bid 1") return 0 ;;
      "$bid 0") return 1 ;;
    esac
  fi
  command -v ping >/dev/null 2>&1 || return 0
  if [ "$(id -u 2>/dev/null)" = "$probe_uid" ]; then
    probe_uid="12346"
  fi
  if iptables -w -t mangle -I POSTROUTING 1 -d 127.0.0.2 -m owner --uid-owner "$probe_uid" -j RETURN 2>/dev/null; then
    ping -c 1 -W 1 127.0.0.2 >/dev/null 2>&1 || true
    pkts=$(iptables -w -t mangle -L POSTROUTING -v -n -x 2>/dev/null | \
      awk -v uid="$probe_uid" '$1 ~ /^[0-9]+$/ && index($0, "127.0.0.2") > 0 && $0 ~ ("(^|[^0-9])" uid "([^0-9]|$)") { print $1; exit }')
    while iptables -w -t mangle -D POSTROUTING -d 127.0.0.2 -m owner --uid-owner "$probe_uid" -j RETURN 2>/dev/null; do :; done
    case "$pkts" in
      ''|*[!0-9]*) res="1" ;;
      0) res="1" ;;
      *)
        res="0"
        log_msg "xt_owner bug detected in mangle POSTROUTING ($pkts pkts matched root probe) — app filter disabled"
        ;;
    esac
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf '%s %s\n' "$bid" "$res" > "$cache_f" 2>/dev/null || true
  fi
  [ "$res" = "1" ]
}

app_features_ok() {
  has_ipt_feature "$1" -m owner --uid-owner 0 -j RETURN &&
  has_ipt_feature "$1" -m connmark --mark 0x1/0x1 -j RETURN &&
  has_ipt_feature "$1" -j CONNMARK --set-xmark 0x1/0x1 &&
  owner_postrouting_ok "$1"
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
  if [ "$REAL_CMD" = "iptables" ]; then
    if [ -n "$uids" ]; then
      printf '%s\n' "$uids" > "$APP_UIDS_FILE"
    else
      : > "$APP_UIDS_FILE"
    fi
    n=$(app_uid_count)
  else
    n=$(printf '%s\n' "$uids" | tr ',' '\n' | grep -cE '^[0-9]+$')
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
  [ "${NFQWS_IPT_CAP_CACHE:-1}" = "0" ] && return 1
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
  [ "${NFQWS_IPT_CAP_CACHE:-1}" = "0" ] && return 0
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

# Probe -m connbytes without leaving nf_conntrack_acct enabled when stopped
_has_connbytes_feature() { # <ipt_cmd>
  local C="${1:-iptables}"
  local acct_file="${PROC_SYS_ROOT:-/proc/sys}/net/netfilter/nf_conntrack_acct"
  local pre_acct="" post_acct="" managed=0 rc=0
  if [ -n "${SYSCTL_STATE:-}" ] && [ -f "$SYSCTL_STATE" ] &&
     grep -q '^net\.netfilter\.nf_conntrack_acct ' "$SYSCTL_STATE" 2>/dev/null; then
    managed=1
  fi
  if [ "$managed" -eq 0 ] && [ "${FW_IN_START:-0}" != "1" ]; then
    if [ -r "$acct_file" ]; then
      pre_acct=$(tr -d ' \t\r\n' < "$acct_file" 2>/dev/null)
    elif command -v sysctl >/dev/null 2>&1; then
      pre_acct=$(sysctl -n net.netfilter.nf_conntrack_acct 2>/dev/null | tr -d ' \t\r\n')
    fi
  fi
  has_ipt_feature "$C" -m connbytes --connbytes-dir=original --connbytes-mode=packets --connbytes 1:15 -j RETURN
  rc=$?
  if [ "$pre_acct" = "0" ]; then
    if [ -r "$acct_file" ]; then
      post_acct=$(tr -d ' \t\r\n' < "$acct_file" 2>/dev/null)
    elif command -v sysctl >/dev/null 2>&1; then
      post_acct=$(sysctl -n net.netfilter.nf_conntrack_acct 2>/dev/null | tr -d ' \t\r\n')
    fi
    if [ "$post_acct" != "0" ]; then
      if [ -w "$acct_file" ]; then
        printf '0\n' > "$acct_file" 2>/dev/null
      elif command -v sysctl >/dev/null 2>&1; then
        sysctl -w net.netfilter.nf_conntrack_acct=0 >/dev/null 2>&1
      fi
    fi
  fi
  return "$rc"
}

detect_limiter() {
  local C="${1:-iptables}"
  if _has_connbytes_feature "$C"; then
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
  _fw_hook_exec "$use_exec" "$CMD" -t mangle -I POSTROUTING "$post_pos" -j "$IPT_GROUP_POST" || return 1
  _fw_hook_exec "$use_exec" "$CMD" -t mangle -I PREROUTING "$pre_pos" -j "$IPT_GROUP_PRE" || return 1
  if [ "$use_exec" = "1" ] && [ "$ENABLE_HOTSPOT" = "1" ]; then
    while "$CMD" -w -t mangle -D FORWARD -j "$IPT_GROUP_FWD" 2>/dev/null; do :; done
    ipt_exec "$CMD" -t mangle -I FORWARD 1 -j "$IPT_GROUP_FWD" || return 1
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
    _fw_hook_main_chains "$CMD" 1 || rc=$?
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

_meta_quic_chain_seq() { # <cmd> <nets_csv> <reject-with> <uids> <app_ok>
  local C="$1" n="$2" rej="$3" uids="$4" app_ok="$5" ex chunk
  $C -w -t filter -N $IPT_GROUP_MQ 2>/dev/null || return 0
  for ex in $IFACE_EXCLUDE; do
    $C -w -t filter -A $IPT_GROUP_MQ -o "$ex" -j RETURN 2>/dev/null || true
  done
  if [ "$app_ok" = "1" ]; then
    if [ "$APP_MODE" = "exclude" ]; then
      for chunk in $uids; do
        $C -w -t filter -A $IPT_GROUP_MQ -m owner --uid-owner "$chunk" -j RETURN 2>/dev/null || true
      done
      _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -j REJECT --reject-with "$rej" || return 0
    else
      for chunk in $uids; do
        _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -m owner --uid-owner "$chunk" -j REJECT --reject-with "$rej" || return 0
      done
    fi
  else
    _meta_quic_reject "$C" -p udp --dport 443 -d "$n" -j REJECT --reject-with "$rej" || return 0
  fi
  $C -w -t filter -I OUTPUT 1 -j $IPT_GROUP_MQ
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    $C -w -t filter -I FORWARD 1 -j $IPT_GROUP_MQ 2>/dev/null
  fi
  return 0
}

_meta_quic_chain() { # <iptables|ip6tables> <nets> <reject-with>
  local C="$1" n ex uids="" chunk app_ok=0 mq_tmp=""
  command -v "$C" >/dev/null 2>&1 || return 0
  n=$(printf '%s' "$2" | tr -s ' ' ',')
  if app_mode_active && [ -s "$APP_UIDS_FILE" ] && has_ipt_feature "$C" -m owner --uid-owner 0 -j RETURN; then
    uids=$(tr ',' '\n' < "$APP_UIDS_FILE" 2>/dev/null | grep -E '^[0-9]+$' | sort -n -u)
    [ -n "$uids" ] && app_ok=1
  fi
  if [ "$app_ok" = "0" ] && [ "$APP_MODE" = "include" ]; then
    # Fail closed: never block Meta QUIC for all apps when include UIDs or xt_owner is missing
    _fw_chain_remove "$C" filter $IPT_GROUP_MQ OUTPUT FORWARD
    return 0
  fi
  if command -v "${C}-restore" >/dev/null 2>&1; then
    mkdir -p "$STATE_DIR" 2>/dev/null
    mq_tmp="$STATE_DIR/mq.${C##*/}.$$"
    {
      echo '*filter'
      echo ":$IPT_GROUP_MQ - [0:0]"
      for ex in $IFACE_EXCLUDE; do
        echo "-A $IPT_GROUP_MQ -o $ex -j RETURN"
      done
      if [ "$app_ok" = "1" ]; then
        if [ "$APP_MODE" = "exclude" ]; then
          for chunk in $uids; do
            echo "-A $IPT_GROUP_MQ -m owner --uid-owner $chunk -j RETURN"
          done
          echo "-A $IPT_GROUP_MQ -p udp --dport 443 -d $n -j REJECT --reject-with $3"
        else
          for chunk in $uids; do
            echo "-A $IPT_GROUP_MQ -p udp --dport 443 -d $n -m owner --uid-owner $chunk -j REJECT --reject-with $3"
          done
        fi
      else
        echo "-A $IPT_GROUP_MQ -p udp --dport 443 -d $n -j REJECT --reject-with $3"
      fi
      echo "-I OUTPUT 1 -j $IPT_GROUP_MQ"
      if [ "$ENABLE_HOTSPOT" = "1" ]; then
        echo "-I FORWARD 1 -j $IPT_GROUP_MQ"
      fi
      echo 'COMMIT'
    } > "$mq_tmp"
    if ipt_restore_exec "$C" "$mq_tmp"; then
      rm -f "$mq_tmp"
      return 0
    fi
    rm -f "$mq_tmp"
  fi
  _meta_quic_chain_seq "$C" "$n" "$3" "$uids" "$app_ok"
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
    local udev idx old record root="${NFQWS_SYSNET:-/sys/class/net}"
    for udev in "$root"/rndis* "$root"/usb* "$root"/ncm*; do
      [ -d "$udev" ] || continue
      record="$STATE_DIR/tether_tx.${udev##*/}"
      idx=$(cat "$udev/ifindex" 2>/dev/null) || continue
      old=$(cat "$udev/tx_queue_len" 2>/dev/null) || continue
      [ "$old" = 1000 ] && continue
      printf '%s %s\n' "$idx" "$old" > "$record" || continue
      ip link set dev "${udev##*/}" txqueuelen 1000 2>/dev/null || rm -f "$record"
    done
  else
    restore_tether_offload
  fi
}

restore_tether_offload() {
  local record dev idx old root="${NFQWS_SYSNET:-/sys/class/net}"
  for record in "$STATE_DIR"/tether_tx.*; do
    [ -f "$record" ] || continue
    dev=${record#"$STATE_DIR/tether_tx."}
    read -r idx old < "$record" || continue
    if [ "$(cat "$root/$dev/ifindex" 2>/dev/null)" = "$idx" ] &&
       [ "$(cat "$root/$dev/tx_queue_len" 2>/dev/null)" = 1000 ]; then
      ip link set dev "$dev" txqueuelen "$old" 2>/dev/null || continue
    fi
    rm -f "$record"
  done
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
  local lim ap="" app_sig="" caps="" cap_cb=0 cap_ow=0
  lim=$(get_strategy_packet_limits "$CONFFILE")
  if [ "$AUTO_PORTS" = "1" ] || [ "$TCP_PORTS" = "auto" ] || [ "$UDP_PORTS" = "auto" ]; then
    ap="$(collect_capture_ports tcp)|$(collect_capture_ports udp)"
  fi
  if app_mode_active; then
    app_sig=$(stat -c '%Y:%s' "$CONFDIR/apps.list" 2>/dev/null || wc -c < "$CONFDIR/apps.list" 2>/dev/null || echo 1)
  fi
  if _has_connbytes_feature iptables >/dev/null 2>&1; then
    cap_cb=1
  fi
  if has_ipt_feature iptables -m owner --uid-owner 0 >/dev/null 2>&1; then
    cap_ow=1
  fi
  caps="cb=${cap_cb}:ow=${cap_ow}${NFQWS_FW_CAP_SALT:+:$NFQWS_FW_CAP_SALT}"
  printf '%s\n' "v6=$IPV6_ENABLED|tp=$TCP_PORTS|up=$UDP_PORTS|q=$NFQUEUE_NUM|po=$PKT_LIMIT_OUT|pi=$PKT_LIMIT_IN|lim=$lim|bq=$BLOCK_QUIC|nf=$NAT_FIX|am=$APP_MODE:$app_sig|cb=$CALLS_BYPASS|mq=$META_QUIC_REJECT|ti=$FILTER_TTL_ICMP|hs=$ENABLE_HOTSPOT|ap=$AUTO_PORTS:$ap|mc=$TCP_MSS_CLAMP|ii=$ISP_INTERFACE|ie=$IFACE_EXCLUDE|$caps"
}

_firewall_family_ok() {
  local CMD="$1" out
  if command -v "$CMD-save" >/dev/null 2>&1; then
    out=$("$CMD-save" -t mangle 2>/dev/null)
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | awk -v p="$IPT_GROUP_POST" -v q="$IPT_GROUP_PRE" \
        -v fwd="$IPT_GROUP_FWD" -v hs="$ENABLE_HOTSPOT" \
        -v qo="$IPT_GROUP_QOUT" -v qi="$IPT_GROUP_QIN" '
        /^-A POSTROUTING / && $0 ~ ("-j " p "([[:space:]]|$)") { pj = 1 }
        /^-A PREROUTING /  && $0 ~ ("-j " q "([[:space:]]|$)") { qj = 1 }
        hs == "1" && /^-A FORWARD / && $0 ~ ("-j " fwd "([[:space:]]|$)") { fj = 1 }
        $0 ~ ("^-A " p " ") {
          if ($0 ~ /NFQUEUE/) pr = 1
          if ($0 ~ ("-j " qo "([[:space:]]|$)")) { pr = 1; need_qo = 1 }
        }
        $0 ~ ("^-A " q " ") {
          if ($0 ~ /NFQUEUE/) qr = 1
          if ($0 ~ ("-j " qi "([[:space:]]|$)")) { qr = 1; need_qi = 1 }
        }
        $0 ~ ("^-A " qo " ") && $0 ~ /NFQUEUE/ { qo_ok = 1 }
        $0 ~ ("^-A " qi " ") && $0 ~ /NFQUEUE/ { qi_ok = 1 }
        END {
          ok = pj && qj && pr && qr
          if (hs == "1" && !fj) ok = 0
          if (need_qo && !qo_ok) ok = 0
          if (need_qi && !qi_ok) ok = 0
          exit ok ? 0 : 1
        }' || return 1
      if [ "$CMD" = "iptables" ] && [ "$NAT_FIX" = "1" ]; then
        "$CMD" -w -t nat -C POSTROUTING -j "$IPT_GROUP_NAT" 2>/dev/null || return 1
      fi
      return 0
    fi
  fi
  "$CMD" -w -t mangle -C POSTROUTING -j "$IPT_GROUP_POST" 2>/dev/null || return 1
  "$CMD" -w -t mangle -C PREROUTING -j "$IPT_GROUP_PRE" 2>/dev/null || return 1
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    "$CMD" -w -t mangle -C FORWARD -j "$IPT_GROUP_FWD" 2>/dev/null || return 1
  fi
  if [ "$CMD" = "iptables" ] && [ "$NAT_FIX" = "1" ]; then
    "$CMD" -w -t nat -C POSTROUTING -j "$IPT_GROUP_NAT" 2>/dev/null || return 1
  fi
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
