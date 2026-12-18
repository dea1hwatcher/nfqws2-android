#!/system/bin/sh
# lib/system.sh — system
# Kernel tuning and system integration: sysctl apply/restore, cgroup
# and CPU affinity, wakelocks, SuSFS/stealth hiding.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

kernel_modules() {
  command -v modprobe >/dev/null 2>&1 || return 0
  modprobe -a -q nfnetlink_queue xt_multiport xt_connbytes xt_NFQUEUE xt_CONNMARK xt_connmark xt_owner nf_conntrack 2>/dev/null
  return 0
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
  local wf="${SYS_POWER_ROOT:-/sys/power}/wake_lock"
  [ -w "$wf" ] 2>/dev/null && echo "nfqws2-android" > "$wf" 2>/dev/null
  return 0
}
# release regardless of WAKELOCK: a stale lock is never freed otherwise
release_wakelock() {
  local wf="${SYS_POWER_ROOT:-/sys/power}/wake_unlock"
  [ -w "$wf" ] 2>/dev/null || return 0
  echo "nfqws2-android" > "$wf" 2>/dev/null
  return 0
}
bench_wakelock_acquire() {
  local wf="${SYS_POWER_ROOT:-/sys/power}/wake_lock"
  if [ -w "$wf" ] 2>/dev/null; then
    echo "nfqws2_bench" > "$wf" 2>/dev/null
  fi
  return 0
}
bench_wakelock_release() {
  local wf="${SYS_POWER_ROOT:-/sys/power}/wake_unlock"
  [ -w "$wf" ] 2>/dev/null || return 0
  echo "nfqws2_bench" > "$wf" 2>/dev/null
  return 0
}

SYSCTL_STATE="$STATE_DIR/sysctls"
# the tests point this at a fixture tree; on the device it is the real one
PROC_SYS_ROOT="${PROC_SYS_ROOT:-/proc/sys}"

_sysctl_node_var() { # <dot.key> -> sets _SYSCTL_NODE
  local k="$1" p=""
  while :; do
    case "$k" in
      *.*) p="$p${k%%.*}/"; k="${k#*.}" ;;
      *) p="$p$k"; break ;;
    esac
  done
  _SYSCTL_NODE="$PROC_SYS_ROOT/$p"
}

_sysctl_write_raw() { # <key> <value> (without updating $SYSCTL_STATE)
  local key="$1" want="$2" node _SYSCTL_NODE
  _sysctl_node_var "$key"
  node="$_SYSCTL_NODE"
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
sysctl_apply() { # journal original and last requested values before writing
  local key="$1" want="$2" node cur _SYSCTL_NODE tmp="$SYSCTL_STATE.tmp.$$"
  _sysctl_node_var "$key"
  node="$_SYSCTL_NODE"
  [ -e "$node" ] || return 0
  cur=$(tr -d ' \t\r\n' < "$node" 2>/dev/null)
  case "$cur" in ''|*[!0-9]*) return 1 ;; esac
  [ "$cur" = "$want" ] && return 0
  mkdir -p "$STATE_DIR" || return 1
  [ -f "$SYSCTL_STATE" ] || : > "$SYSCTL_STATE" || return 1
  if ! awk -v k="$key" -v before="$cur" -v after="$want" '
    $1 == k { if (NF == 2 || $3 == before) before = $2; next }
    { print }
    END { print k, before, after }
  ' "$SYSCTL_STATE" > "$tmp" || ! mv -f "$tmp" "$SYSCTL_STATE"; then
    rm -f "$tmp"; return 1
  fi
  _sysctl_write_raw "$key" "$want"
}

sysctl_restore() {
  local key old applied now _SYSCTL_NODE tmp="$SYSCTL_STATE.retry.$$"
  [ -f "$SYSCTL_STATE" ] || return 0
  : > "$tmp" || return 1
  while read -r key old applied; do
    if [ -z "$key" ] || [ -z "$old" ]; then continue; fi
    _sysctl_node_var "$key"
    now=$(tr -d ' \t\r\n' < "$_SYSCTL_NODE" 2>/dev/null)
    # Legacy two-column entries have no recorded applied value.
    if [ -n "$now" ]; then
      [ "$now" = "$old" ] && continue
      if [ -n "$applied" ] && [ "$now" != "$applied" ]; then continue; fi
      _sysctl_write_raw "$key" "$old" && continue
    elif [ -z "$applied" ] && [ ! -e "$_SYSCTL_NODE" ]; then
      continue
    fi
    printf '%s %s %s\n' "$key" "$old" "$applied" >> "$tmp" || return 1
  done < "$SYSCTL_STATE"
  if [ -s "$tmp" ]; then
    mv -f "$tmp" "$SYSCTL_STATE"
    return 1
  fi
  rm -f "$tmp" "$SYSCTL_STATE"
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
