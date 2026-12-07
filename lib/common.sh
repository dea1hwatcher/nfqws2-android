#!/system/bin/sh
# Module shell library: the implementation is split by domain under lib/.
# This file stays the single entry point, so every caller keeps sourcing
# lib/common.sh and gets the whole library in the original order of definition.
[ -n "$MODDIR" ] || { echo "MODDIR is not set" >&2; return 1 2>/dev/null || exit 1; }

. "$MODDIR/lib/core.sh"
. "$MODDIR/lib/conf.sh"
. "$MODDIR/lib/fw.sh"
. "$MODDIR/lib/bench.sh"
. "$MODDIR/lib/net.sh"
. "$MODDIR/lib/probe.sh"
. "$MODDIR/lib/system.sh"
