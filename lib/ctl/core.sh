#!/system/bin/sh
# lib/ctl/core.sh — core
# Chunked payload upload, base64 codecs, JSON/uptime/restart helpers,
# file/text sharing, Monet system palette, stealth mode, audit logging,
# and daemon CPU affinity.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# Large payloads (>100 KB) exceed kernel argument length limit (E2BIG).
# Uploaded in chunks via 'upload' command and referenced via @up:<tag>.
UPLOAD_DIR="$STATE_DIR/upload"
BACKUP_DIR="${NFQWS_BACKUP_DIR:-/sdcard/Download}"
upload_file() { # <@up:tag> -> file path or exit code 1
  local tk="${1#@up:}"
  case "$1" in @up:*) ;; *) return 1 ;; esac
  case "$tk" in ''|*[!a-z0-9]*) return 1 ;; esac
  printf '%s' "$UPLOAD_DIR/$tk"
}
b64d() {
  local f rc=0
  if f=$(upload_file "$1"); then
    if [ ! -f "$f" ]; then
      return 1
    fi
    if command -v base64 >/dev/null 2>&1; then
      base64 -d < "$f" 2>/dev/null || rc=$?
    else
      busybox base64 -d < "$f" 2>/dev/null || rc=$?
    fi
    rm -f "$f"
    return "$rc"
  fi
  if command -v base64 >/dev/null 2>&1; then printf '%s' "$1" | base64 -d 2>/dev/null
  else printf '%s' "$1" | busybox base64 -d 2>/dev/null; fi
}
b64e() {
  if command -v base64 >/dev/null 2>&1; then base64 "$@"
  else busybox base64 "$@"; fi
}

# Quotes, backslashes, and control characters break JSON. Use [:cntrl:], not
# '\000-\037', as toybox tr removes hyphens incorrectly.
_json_clean_var() { # <varname> <raw_value>
  local _jv="$2"
  case "$_jv" in
    '') ;;
    *[!A-Za-z0-9_.:/+@~,=-]*) _jv=$(printf '%s' "$_jv" | tr -d '"\\[:cntrl:]') ;;
  esac
  eval "$1=\$_jv"
}
json_str() {
  case "$1" in
    '') ;;
    *[!A-Za-z0-9_.:/+@~,=-]*) printf '%s' "$1" | tr -d '"\\[:cntrl:]' ;;
    *) printf '%s' "$1" ;;
  esac
}

uptime_cs() {
  local u s f
  u=$(cat /proc/uptime 2>/dev/null) || return 1
  u="${u%% *}"
  case "$u" in
    ''|*[!0-9.]*) return 1 ;;
    *.*) s="${u%%.*}"; f="${u#*.}00" ;;
    *) s="$u"; f="00" ;;
  esac
  while [ ${#f} -gt 2 ]; do f="${f%?}"; done
  while case "$s" in 0?*) s="${s#0}" ;; *) false ;; esac; do :; done
  while case "$f" in 0?*) f="${f#0}" ;; *) false ;; esac; do :; done
  printf '%d' "$(( ${s:-0} * 100 + ${f:-0} ))" 2>/dev/null
}

# Exit code of this function is last in save-conf-b64/set/set-mode branches;
# use if rather than && so saving config when stopped does not exit with 1.
need_restart_note() { if is_running; then echo "Изменения применятся после перезапуска службы"; fi; }

# ---------------------------------------------------------------- share file
# Shares file via file:// (root file manager) or text content in EXTRA_TEXT
share_file_ok() {
  case "$1" in
    */../*) return 1 ;;   # '*' in pattern matches '/' and '..'
    "$CONFFILE") ;;
# Strategy file share (path resolved via strategy-path)
    "$MODDIR/defaults/nfqws2.conf") ;;
    "$STRATEGIES_DIR"/*.conf) case "${1#"$STRATEGIES_DIR"/}" in */*) return 1 ;; esac ;;
    "$USER_STRATEGIES_DIR"/*.conf) case "${1#"$USER_STRATEGIES_DIR"/}" in */*) return 1 ;; esac ;;
    "$IMPORTS_DIR"/*.conf) case "${1#"$IMPORTS_DIR"/}" in */*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  [ -f "$1" ]
}
# Share file via content:// Uri readable by non-root apps.
# Copies file to $BACKUP_DIR/.share, scans via MediaStore, and grants read intent.
share_mime() { case "$1" in *.tar) echo application/x-tar ;; *.zip) echo application/zip ;; *.txt|*.log|*.conf|*.tsv|*.list) echo text/plain ;; *) echo application/octet-stream ;; esac; }
share_uri() { # <path in /storage/emulated/0> <mime> -> content://... and method separated by TAB
  local rf="$1"
  local u
  local rel
  u=$(content call --uri content://media --method scan_file --arg "$rf" 2>/dev/null | grep -o 'content://[^ ,}]*' | head -n 1)
  [ -n "$u" ] && { printf '%s\tscan\n' "$u"; return 0; }
  am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file://$rf" >/dev/null 2>&1
  u=$(content query --uri content://media/external/file --projection _id --where "_data='$rf'" 2>/dev/null |
    grep -o '_id=[0-9]*' | head -n 1 | sed 's#_id=#content://media/external/file/#')
  [ -n "$u" ] && { printf '%s\tquery\n' "$u"; return 0; }
  u=$(content insert --uri content://media/external/file --bind _data:s:"$rf" --bind mime_type:s:"$2" 2>/dev/null | grep -o 'content://[^ ]*')
  [ -n "$u" ] && { printf '%s\tinsert\n' "$u"; return 0; }
  rel=${rf#/storage/emulated/0/}
  case "$rel" in "$rf"|*[!A-Za-z0-9._/-]*) ;; *)
    printf 'content://com.android.externalstorage.documents/document/primary%%3A%s\tdocuments\n' "$(printf '%s' "$rel" | sed 's#/#%2F#g')"
    return 0 ;;
  esac
  printf 'file://%s\tfile\n' "$rf"
}
share_stream() { # <file> <name>
  local f="$1"
  local rf
  local u
  local how
  local out
  local mime
  local dir
  case "$f" in
    /sdcard/*) rf="/storage/emulated/0/${f#/sdcard/}" ;;
    /storage/emulated/0/*) rf="$f" ;;
    *)
# Non-shared storage: copy to $BACKUP_DIR/.share
      dir="$BACKUP_DIR/.share"
      case "$f" in "$dir"/*) ;; *) rm -rf "$dir"; mkdir -p "$dir" 2>/dev/null
        cp -f "$f" "$dir/$2" 2>/dev/null || { echo "Не удалось скопировать файл в $dir" >&2; return 1; }
        f="$dir/$2" ;; esac
      chmod 0666 "$f" 2>/dev/null
      case "$f" in /sdcard/*) rf="/storage/emulated/0/${f#/sdcard/}" ;; *) rf="$f" ;; esac ;;
  esac
  mime=$(share_mime "$2")
  out=$(share_uri "$rf" "$mime"); u=${out%%	*}; how=${out#*	}
  local nm="$2"
  set -- am start -a android.intent.action.SEND --user 0 -d "$u" -t "$mime" --eu android.intent.extra.STREAM "$u" \
    --es android.intent.extra.SUBJECT "$nm" --es android.intent.extra.TITLE "$nm" -f 0x10000001
  # Run am as shell (uid 2000) so Android allows Uri permission grants (0x1)
  local who=root
  local cmd
  local a
  if [ "$(su 2000 -c 'id -u' 2>/dev/null)" = 2000 ]; then
    cmd=""; for a; do cmd="$cmd '$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'"; done
    out=$(su 2000 -c "$cmd" 2>&1); who=shell
    case "$out" in *Error*|*Exception*) log_msg "поделиться: am от shell: $out — повтор от root"; who=root; out=$("$@" 2>&1) ;; esac
  else
    out=$("$@" 2>&1)
  fi
  log_msg "поделиться: $nm — $u ($how, от $who)"
# Verify Uri permission grant via logcat
  a=$(logcat -d -t 400 2>/dev/null | grep -m 1 -E 'cannot issue a Uri permission|Permission Denial.*(grant|Uri)')
  [ -n "$a" ] && log_msg "поделиться: logcat: ${a#*: }"
  case "$out" in *Error*|*Exception*) log_msg "поделиться: am: $out"; echo "Не удалось открыть «Поделиться»: $out" >&2; return 1 ;; esac
  return 0
}
# share-saved <path>: share file already in public storage (smart, backup, logs)
cmd_share_saved() {
  case "$1" in */../*|*/..) echo "Этим файлом делиться нельзя" >&2; return 1 ;; esac
  case "$1" in /sdcard/*|/storage/emulated/0/*) ;; *) echo "Этим файлом делиться нельзя" >&2; return 1 ;; esac
  [ -f "$1" ] || { echo "Нет файла $1" >&2; return 1; }
  share_stream "$1" "${1##*/}" && echo OK
}
cmd_share() { # <file|text> <path>
  share_file_ok "$2" || { echo "Этим файлом делиться нельзя" >&2; return 1; }
  local out
  if [ "$1" = text ]; then
    [ "$(wc -c < "$2")" -lt 90000 ] || { echo "Файл слишком большой, чтобы отправить текстом" >&2; return 1; }
    out=$(am start -a android.intent.action.SEND --user 0 -t text/plain --es android.intent.extra.SUBJECT "${2##*/}" \
      --es android.intent.extra.TEXT "$(cat "$2")" 2>&1)
    case "$out" in *Error*|*Exception*) echo "Не удалось открыть «Поделиться»: $out" >&2; return 1 ;; esac
    echo OK
  else
    share_stream "$2" "${2##*/}" && echo OK
  fi
}

# ---------------------------------------------------------------- system theme colors
# Material You theme colors extracted via cmd overlay lookup; cached in state/monet.cache
MONET_ROLES="primary on_primary primary_container on_primary_container secondary on_secondary secondary_container on_secondary_container tertiary on_tertiary tertiary_container on_tertiary_container error on_error error_container on_error_container background on_background surface on_surface surface_variant on_surface_variant surface_dim surface_bright surface_container_lowest surface_container_low surface_container surface_container_high surface_container_highest outline outline_variant"
MONET_FIXED="primary_fixed primary_fixed_dim on_primary_fixed on_primary_fixed_variant secondary_fixed secondary_fixed_dim on_secondary_fixed on_secondary_fixed_variant tertiary_fixed tertiary_fixed_dim on_tertiary_fixed on_tertiary_fixed_variant"
cmd_monet_system() {
  local key
  local cache="$STATE_DIR/monet.cache"
  local tmp
  local style
  local seed
  local n=0
  local r
  local m
  local name
  local f
  key=$(settings get secure theme_customization_overlay_packages 2>/dev/null | tr -d '\r\n')
  case "$key" in ''|null) key="" ;; esac
  if [ -f "$cache" ] && [ "$(head -n 1 "$cache")" = "key $key" ]; then
    tail -n +2 "$cache"; return 0
  fi
  style=$(printf '%s' "$key" | sed -n 's/.*"android\.theme\.customization\.theme_style"[[:space:]]*:[[:space:]]*"\([A-Z_]*\)".*/\1/p')
  seed=$(printf '%s' "$key" | sed -n 's/.*"android\.theme\.customization\.system_palette"[[:space:]]*:[[:space:]]*"\(#\{0,1\}\)\([0-9A-Fa-f]\{6,8\}\)".*/\2/p')
  [ ${#seed} -eq 8 ] && seed=${seed#??}
  tmp="$STATE_DIR/monet.d.$$"; rm -rf "$tmp"; mkdir -p "$tmp" || return 1
# Batch 12 requests per command to minimize Java startup overhead
  for r in $MONET_ROLES $MONET_FIXED; do
    case " $MONET_FIXED " in *" $r "*) set -- "$r:fixed" ;; *) set -- "$r:light" "$r:dark" ;; esac
    for m in "$@"; do
      name="system_${m%%:*}"; [ "${m#*:}" = fixed ] || name="${name}_${m#*:}"
      ( v=$(cmd overlay lookup android "android:color/$name" 2>/dev/null | grep -oiE '#[0-9a-f]{6,8}' | tail -n 1)
        [ -n "$v" ] && printf '%s %s #%s\n' "${m%%:*}" "${m#*:}" "$(printf '%s' "${v#\#}" | tail -c 6 | tr 'A-F' 'a-f')" > "$tmp/$name" ) &
      n=$((n + 1))
      [ $((n % 12)) -eq 0 ] && wait
    done
  done
  wait
  {
    echo "key $key"
    [ -n "$style" ] && echo "style $style"
    [ -n "$seed" ] && echo "seed #$(printf '%s' "$seed" | tr 'A-F' 'a-f')"
# Pre-Android 14 fallback: return style and seed
    for f in "$tmp"/*; do [ -f "$f" ] && cat "$f"; done
    true
  } > "$cache.tmp.$$" && mv -f "$cache.tmp.$$" "$cache" || rm -f "$cache.tmp.$$"
  rm -rf "$tmp"
  tail -n +2 "$cache"
}

cmd_stealth() {
  apply_stealth_hiding
  local cap
  local sbin
  local dhandler
  cap=$(detect_stealth_capabilities 2>/dev/null)
  case "$cap" in
    susfs:*)
      sbin="${cap#susfs:}"
      echo "stealth: active (SuSFS $sbin)"
      ;;
    ksud_umount)
      echo "stealth: active (KernelSU ksud umount)"
      ;;
    denylist:*)
      dhandler="${cap#denylist:}"
      echo "stealth: active (Denylist handler $dhandler)"
      ;;
    *)
      echo "stealth: standard (none)"
      ;;
  esac
}

# Audit log state-modifying actions prior to execution
user_action() { # <command> [args] -> description | empty if not action
  case "$1" in
    start) echo "service started" ;;
    stop) echo "service stopped" ;;
    restart) echo "service restarted" ;;
    reload) echo "lists reloaded" ;;
    set-strategy) echo "selected strategy $2" ;;
    strategy-reset) echo "reset strategy $2" ;;
    strategy-save-b64) echo "saved strategy $2" ;;
    save-conf-b64) echo "saved nfqws2.conf" ;;
    reset-conf) echo "nfqws2.conf reset to defaults" ;;
    import-add-b64) echo "imported strategy" ;;
    delete-import) echo "deleted imported strategy $2" ;;
    rename-import) echo "renamed strategy $2 -> $3" ;;
    save-list-b64) echo "list $2 saved" ;;
    add-domain) echo "added domain $2${3:+ to $3}" ;;
    clear-auto) echo "auto.list cleared" ;;
    reset-lists) echo "lists reset to defaults" ;;
    set) echo "setting $2=$3" ;;
    set-mode) echo "list mode: $2" ;;
    home-pause) echo "home Wi-Fi pause: ${2:-toggle}" ;;
    net-recheck) echo "network recheck" ;;
    backup-create) echo "backup created" ;;
    backup-restore|backup-restore-b64) echo "restoring from backup${2:+ $2}" ;;
    smart-import-b64) echo "imported smart mode data" ;;
    smart-turbo) echo "turbo learning: ${2:-on}" ;;
    smart-reset) if [ "${2:-all}" = all ]; then echo "smart mode: cleared all learned data (all networks)"
      else echo "smart mode: cleared learned data for network $2"; fi ;;
    clear-logs) echo "logs cleared" ;;
  esac
}

cmd_set_cpu_affinity() {
  local p
  load_conf >/dev/null 2>&1
  is_running || return 0
  p=$(cat "$PIDFILE" 2>/dev/null)
  [ -n "$p" ] || return 0
  if [ "${CPU_AFFINITY:-1}" = "0" ]; then
    reset_cpu_affinity "$p"
  else
    apply_cpu_affinity "$p"
  fi
}
