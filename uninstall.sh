#!/system/bin/sh
MODDIR="${0%/*}"
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac
# Release the named wakelock; it can outlive the module process
if [ -w /sys/power/wake_unlock ] 2>/dev/null; then
  echo nfqws2-android > /sys/power/wake_unlock 2>/dev/null
  echo nfqws2_bench > /sys/power/wake_unlock 2>/dev/null
fi
[ -f "$MODDIR/service.sh" ] || MODDIR=/data/adb/modules/nfqws2-android
# Avoid calling kill with an empty PID and verify cmdline before killing
kill_if_mod() {
  local p="$1" pat="$2" cmd=""
  [ -n "$p" ] || return 0
  if [ -r "/proc/$p/cmdline" ]; then
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in *"$pat"*) kill "$p" 2>/dev/null ;; esac
  else
    kill "$p" 2>/dev/null
  fi
}
wpid=$(cat /data/adb/nfqws2/state/watchdog.pid 2>/dev/null)
if [ -n "$wpid" ]; then kill_if_mod "$wpid" "service.sh"; fi
wnpid=$(cat /data/adb/nfqws2/state/netwatch.pid 2>/dev/null)
if [ -n "$wnpid" ]; then kill_if_mod "$wnpid" "service.sh"; fi
wlpid=$(cat /data/adb/nfqws2/state/wlwatch.pid 2>/dev/null)
if [ -n "$wlpid" ]; then kill_if_mod "$wlpid" "service.sh"; fi
skpid=$(cat /data/adb/nfqws2/state/smartkill.pid 2>/dev/null)
if [ -n "$skpid" ]; then kill_if_mod "$skpid" "service.sh"; fi
prpid=$(cat /data/adb/nfqws2/state/probe.pid 2>/dev/null)
if [ -n "$prpid" ]; then kill_if_mod "$prpid" "nfqws2-ctl"; fi
sh "$MODDIR/service.sh" stop >/dev/null 2>&1
for _w in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  _alive=0
  for p in "$wpid" "$wnpid" "$wlpid" "$skpid" "$prpid" $(pidof nfqws2 2>/dev/null); do
    case "$p" in ''|*[!0-9]*) continue ;; esac
    if kill -0 "$p" 2>/dev/null; then
      if [ -r "/proc/$p/cmdline" ]; then
        cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
        case "$cmd" in *"$MODDIR"*|*nfqws2-android*|*service.sh*|*nfqws2-ctl*) _alive=1; break ;; esac
      else
        _alive=1; break
      fi
    fi
  done
  [ "$_alive" = "0" ] && break
  sleep 0.2 2>/dev/null || sleep 1
done
for p in $(pidof nfqws2 2>/dev/null); do
  if [ -r "/proc/$p/cmdline" ]; then
    cmd=$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)
    case "$cmd" in *"$MODDIR"*|*nfqws2-android*) kill -9 "$p" 2>/dev/null ;; esac
  fi
done
rm -f /data/adb/ap/bin/nfqws2-ctl /data/adb/ap/bin/zapret2-status \
      /data/adb/ksu/bin/nfqws2-ctl /data/adb/ksu/bin/zapret2-status \
      /sbin/nfqws2-ctl /sbin/zapret2-status \
      /debug_ramdisk/nfqws2-ctl /debug_ramdisk/zapret2-status 2>/dev/null
# Restore Android tether offload / DUN flags if service.sh stop did not clear them
if [ -f /data/adb/nfqws2/state/tether_offload_orig ]; then
  while IFS= read -r _line || [ -n "$_line" ]; do
    _k="${_line%%=*}"
    _v="${_line#*=}"
    case "$_k" in
      setting)
        if command -v settings >/dev/null 2>&1; then
          case "$_v" in
            ""|null) settings delete global tether_offload_disabled 2>/dev/null || true ;;
            *)       settings put global tether_offload_disabled "$_v" 2>/dev/null || true ;;
          esac
        fi
        ;;
      bpf)
        if command -v device_config >/dev/null 2>&1; then
          case "$_v" in
            ""|null) device_config delete tethering override_bpf_offload 2>/dev/null || true ;;
            *)       device_config put tethering override_bpf_offload "$_v" 2>/dev/null || true ;;
          esac
        fi
        ;;
    esac
  done < /data/adb/nfqws2/state/tether_offload_orig
fi
if [ -f /data/adb/nfqws2/state/tether_dun_orig ] && command -v settings >/dev/null 2>&1; then
  _dun_val=$(cat /data/adb/nfqws2/state/tether_dun_orig 2>/dev/null | tr -d '\r\n')
  case "$_dun_val" in
    ""|null) settings delete global tether_dun_required 2>/dev/null || true ;;
    *)       settings put global tether_dun_required "$_dun_val" 2>/dev/null || true ;;
  esac
fi
# Remove runtime state, net strategies, logs, and configuration on uninstall
rm -rf /data/adb/nfqws2/state
rm -rf /data/adb/nfqws2 2>/dev/null || true
exit 0
