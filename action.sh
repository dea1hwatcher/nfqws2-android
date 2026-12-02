#!/system/bin/sh
case "$0" in */*) MODDIR="${0%/*}" ;; *) MODDIR=. ;; esac
case "$MODDIR" in /*) ;; *) MODDIR="$(cd "$MODDIR" 2>/dev/null && pwd)" ;; esac
CTL="$MODDIR/bin/nfqws2-ctl"
if sh "$CTL" is-running >/dev/null 2>&1; then
  echo "Служба запущена -> останавливаю"
  sh "$CTL" stop
else
  echo "Служба остановлена -> запускаю"
  sh "$CTL" start
fi
echo
sh "$CTL" status
