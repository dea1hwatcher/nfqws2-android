#!/system/bin/sh

# grab own info (version)
version=$(sed -n 's/^version=//p' "$MODPATH/module.prop" | tr -d '\r')

ui_print "********************"
ui_print "- nfqws2-android"
ui_print "- $version "
ui_print "********************"

case "$ARCH" in
  arm64) BIN=android-arm64 ;;
  arm) BIN=android-arm ;;
  x86_64) BIN=android-x86_64 ;;
  x86) BIN=android-x86 ;;
  *) abort "! Unsupported architecture: ${ARCH:-unknown}" ;;
esac
ui_print "- Architecture: $ARCH -> $BIN"

rm -rf "$MODPATH/tests" "$MODPATH/tools" "$MODPATH/.workbuddy-ai" \
       "$MODPATH/.git" "$MODPATH/.github" "$MODPATH/.gitattributes" \
       "$MODPATH/.gitignore" "$MODPATH/CONTRIBUTING.md" "$MODPATH/AGENTS.md" \
       "$MODPATH/java" "$MODPATH/docs" "$MODPATH/update.json" "$MODPATH/upstreams.json"
rm -f "$MODPATH"/*.zip

for f in \
  service.sh action.sh post-fs-data.sh boot-completed.sh uninstall.sh \
  lib/common.sh lib/core.sh lib/conf.sh lib/fw.sh lib/bench.sh lib/net.sh lib/probe.sh lib/system.sh \
  lib/ctl/core.sh lib/ctl/conf.sh lib/ctl/catalog.sh lib/ctl/status.sh lib/ctl/lint.sh lib/ctl/logs.sh lib/ctl/probe.sh lib/ctl/smart.sh lib/ctl/bench.sh \
  bin/nfqws2-ctl system/bin/nfqws2-ctl defaults/nfqws2.conf \
  "binaries/$BIN/nfqws2"
do
  [ -s "$MODPATH/$f" ] || abort "! Missing or empty module file: $f"
done

cp -f "$MODPATH/binaries/$BIN/nfqws2" "$MODPATH/bin/nfqws2" ||
  abort "! Failed to install nfqws2 binary"
[ -s "$MODPATH/bin/nfqws2" ] || abort "! Installed nfqws2 binary is empty"
rm -rf "$MODPATH/binaries"

# Module icon for Magisk / KernelSU / APatch / MMRL managers
if [ -f "$MODPATH/webroot/icon.png" ]; then
  cp -f "$MODPATH/webroot/icon.png" "$MODPATH/icon.png" 2>/dev/null || true
fi

CONF=/data/adb/nfqws2
mkdir -p "$CONF/lists" "$CONF/state" "$CONF/logs" "$CONF/imports" "$CONF/strategies" ||
  abort "! Cannot create $CONF; check /data/adb access"
rm -f "$CONF/state/youtube_patch" "$CONF/state/iptables-capabilities" "$CONF/state/sim_slot"

if [ -f "$CONF/nfqws2.conf" ]; then
  if ! sh -n "$CONF/nfqws2.conf" 2>/dev/null; then
    ui_print "! Existing config has syntax errors; resetting to default"
    cp -f "$MODPATH/defaults/nfqws2.conf" "$CONF/nfqws2.conf" || abort "! Failed to reset config"
    echo "default" > "$CONF/state/active_strategy"
  else
    ui_print "- Keeping existing config: $CONF/nfqws2.conf"
    cp -f "$MODPATH/defaults/nfqws2.conf" "$CONF/nfqws2.conf.dist" ||
      abort "! Failed to save the default config"
  fi
else
  cp -f "$MODPATH/defaults/nfqws2.conf" "$CONF/nfqws2.conf" ||
    abort "! Failed to create $CONF/nfqws2.conf"
  echo "default" > "$CONF/state/active_strategy"
  ui_print "- Created config: $CONF/nfqws2.conf"
fi

# Migrate deduplicated blob references in preserved user configs
for cf in "$CONF/nfqws2.conf" "$CONF"/imports/*.conf "$CONF"/strategies/*.conf; do
  [ -f "$cf" ] || continue
  if grep -qE '(quic_initial_www_google_com|tls_clienthello_www_google_com|ACTIVE_DISCORD_UDP|discord_udp)\.bin' "$cf" 2>/dev/null; then
    sed -e 's/quic_initial_www_google_com\.bin/quic_initial.bin/g' \
        -e 's/tls_clienthello_www_google_com\.bin/tls_clienthello.bin/g' \
        -e 's/ACTIVE_DISCORD_UDP\.bin/quic_initial_steamcommunity_com.bin/g' \
        -e 's/discord_udp\.bin/quic_initial_steamcommunity_com.bin/g' \
        "$cf" > "$cf.migr.$$" 2>/dev/null && [ -s "$cf.migr.$$" ] && { mv -f "$cf.migr.$$" "$cf" && chmod 0644 "$cf" 2>/dev/null || true; } || rm -f "$cf.migr.$$"
  fi
done

if [ ! -f "$CONF/state/active_strategy" ]; then
  echo "default" > "$CONF/state/active_strategy"
fi

DIST="$CONF/lists/.dist"
PEND="$CONF/lists/.pending"
mkdir -p "$DIST" "$PEND" || abort "! Cannot create list update directories"

for src in "$MODPATH"/lists/*.list; do
  [ -f "$src" ] || continue
  f=${src##*/}
  dst="$CONF/lists/$f"

  if [ "$f" = auto.list ]; then
    if [ ! -f "$dst" ]; then
      cp -f "$src" "$dst" || abort "! Failed to install $f"
    fi
    cp -f "$src" "$DIST/$f" || abort "! Failed to save release copy of $f"
    continue
  fi

  if [ "$f" = "geoblock.list" ] && [ -f "$dst" ] && grep -q '^www\.google\.com$' "$dst" 2>/dev/null; then
    sed -i '/^www\.google\.com$/d' "$dst" 2>/dev/null || true
  fi

  if [ ! -f "$dst" ] || cmp -s "$src" "$dst"; then
    cp -f "$src" "$dst" || abort "! Failed to install $f"
    rm -f "$PEND/$f"
  elif [ -f "$DIST/$f" ] && cmp -s "$src" "$DIST/$f"; then
    :
  elif [ -f "$DIST/$f" ] && cmp -s "$dst" "$DIST/$f"; then
    cp -f "$src" "$dst" || abort "! Failed to update $f"
    rm -f "$PEND/$f"
  else
    case " user exclude ipset ipset_exclude probe_hosts " in
      *" ${f%.list} "*)
        cp -f "$src" "$PEND/$f" || abort "! Failed to save pending update for $f"
        ui_print "- $f has local changes; the release version is available in the WebUI"
        ;;
      *)
        cp -f "$src" "$dst" || abort "! Failed to migrate $f"
        rm -f "$PEND/$f"
        ;;
    esac
  fi

  cp -f "$src" "$DIST/$f" || abort "! Failed to save release copy of $f"
done

if [ ! -f "$CONF/apps.list" ]; then
  printf '%s\n' "# App packages (APP_MODE=include|exclude), one per line" > "$CONF/apps.list" ||
    abort "! Failed to create $CONF/apps.list"
fi
if [ ! -f "$CONF/home_wifi.list" ]; then
  printf '%s\n' "# Home Wi-Fi SSIDs, one per line" > "$CONF/home_wifi.list" ||
    abort "! Failed to create $CONF/home_wifi.list"
fi

if [ -d "$MODPATH/strategy-catalogs" ]; then
  mkdir -p "$CONF/strategy-catalogs" || abort "! Failed to create $CONF/strategy-catalogs"
  cp -rf "$MODPATH/strategy-catalogs"/* "$CONF/strategy-catalogs/" 2>/dev/null || true
fi

# set perms to nfqws2
busybox chmod +x "$MODPATH/bin/nfqws2" 2>/dev/null || chmod +x "$MODPATH/bin/nfqws2" 2>/dev/null || true
busybox chmod +x "$MODPATH/bin/nfqws2-ctl" 2>/dev/null || chmod +x "$MODPATH/bin/nfqws2-ctl" 2>/dev/null || true
busybox chmod +x "$MODPATH/service.sh" "$MODPATH/action.sh" "$MODPATH/uninstall.sh" 2>/dev/null || chmod +x "$MODPATH/service.sh" "$MODPATH/action.sh" "$MODPATH/uninstall.sh" 2>/dev/null
busybox chmod +x "$MODPATH/boot-completed.sh" "$MODPATH/post-fs-data.sh" 2>/dev/null || chmod +x "$MODPATH/boot-completed.sh" "$MODPATH/post-fs-data.sh" 2>/dev/null
busybox chmod +x "$MODPATH/system/bin/nfqws2-ctl" 2>/dev/null || chmod +x "$MODPATH/system/bin/nfqws2-ctl" 2>/dev/null

# CLI symlinks for APatch, KernelSU, and Magisk environments
for p in /data/adb/ap/bin /data/adb/ksu/bin; do
  if [ -d "$p" ]; then
    ln -sf /data/adb/modules/nfqws2-android/bin/nfqws2-ctl "$p/nfqws2-ctl" 2>/dev/null || true
    ln -sf /data/adb/modules/nfqws2-android/system/bin/zapret2-status "$p/zapret2-status" 2>/dev/null || true
  fi
done

# SELinux reference context cloning (bindhosts stealth pattern)
ref_ctx="/system/bin/sh"
[ -f "$ref_ctx" ] || ref_ctx="/system/bin"
for w in "$MODPATH"/system/bin/*; do
  if [ -f "$w" ]; then
    busybox chmod 755 "$w" 2>/dev/null || chmod 755 "$w" 2>/dev/null || true
    busybox chcon --reference="$ref_ctx" "$w" 2>/dev/null || chcon --reference="$ref_ctx" "$w" 2>/dev/null || true
  fi
done

# Set initial ready status for root managers
if [ -f "$MODPATH/module.prop" ]; then
  sed -i 's/^description=.*/description=status: ready 🚀/g' "$MODPATH/module.prop" 2>/dev/null || true
fi
