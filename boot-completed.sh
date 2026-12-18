#!/system/bin/sh
# lifecycle hook called by Magisk, KernelSU, or APatch
umask 077
MODDIR="${0%/*}"
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac
[ -f "$MODDIR/service.sh" ] || MODDIR=/data/adb/modules/nfqws2-android
. "$MODDIR/lib/common.sh"
load_conf >/dev/null 2>&1

log_msg "boot-completed: running hook (sys.boot_completed=1)"
[ -f "$CONFDIR/disable" ] && exit 0

# restore the service after boot if it should be running
did_autostart=0
if [ "$AUTOSTART" = "1" ] || [ -f "$DESIRED_FILE" ]; then
  if ! is_running; then
    if [ ! -f "$HOME_PAUSED_FILE" ]; then
      log_msg "boot-completed: nfqws2 is inactive after system boot — restoring..."
      sh "$MODDIR/service.sh" autostart >/dev/null 2>&1
      did_autostart=1
    fi
  else
    protect_process "$(cat "$PIDFILE" 2>/dev/null)"
    if ! firewall_ok; then
      log_msg "boot-completed: restoring firewall rules"
      sh "$MODDIR/service.sh" firewall_apply_running >/dev/null 2>&1
    fi
  fi
fi

# ensure watchdog and netwatch are running (autostart_service already does this)
if [ "$did_autostart" = "0" ]; then
  sh "$MODDIR/service.sh" ensure_watchdog >/dev/null 2>&1
fi

if [ "$ENABLE_HOTSPOT" = "1" ] && { [ "$did_autostart" = "0" ] || ! is_running; } && command -v settings >/dev/null 2>&1; then
  if [ ! -f "$STATE_DIR/tether_dun_orig" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    settings get global tether_dun_required 2>/dev/null > "$STATE_DIR/tether_dun_orig" || true
  fi
  settings put global tether_dun_required 0 2>/dev/null || true
fi

# refresh stealth hiding mechanisms unless already applied for this kernel boot
_bc_bid=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
if [ -z "$_bc_bid" ] || [ "$_bc_bid" != "$(cat "$STATE_DIR/stealth_boot" 2>/dev/null)" ]; then
  apply_stealth_hiding >/dev/null 2>&1 || true
fi

exit 0
