#!/system/bin/sh
# lib/ctl/conf.sh — conf
# List path lookup, config mutations, strategy switching and builds,
# imported strategy ingestion, app package listing, and domain list
# updates and linting.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

list_file() {
  case "$1" in
    user|user.list) echo "$LISTS_DIR/user.list" ;;
    exclude|exclude.list) echo "$LISTS_DIR/exclude.list" ;;
    ipset|ipset.list) echo "$LISTS_DIR/ipset.list" ;;
    ipset_exclude|ipset_exclude.list) echo "$LISTS_DIR/ipset_exclude.list" ;;
    auto|auto.list) echo "$LISTS_DIR/auto.list" ;;
    probe_hosts|probe_hosts.list) echo "$LISTS_DIR/probe_hosts.list" ;;
    probe_ru|probe_ru.list) echo "$LISTS_DIR/probe_ru.list" ;;
    tcp16|tcp16.list) echo "$LISTS_DIR/tcp16.list" ;;
    probe_dns|probe_dns.list) echo "$LISTS_DIR/probe_dns.list" ;;
    probe_tg|probe_tg.list) echo "$LISTS_DIR/probe_tg.list" ;;
    probe_bench|probe_bench.list) echo "$LISTS_DIR/probe_bench.list" ;;
    quic_unsupported|quic_unsupported.list) echo "$LISTS_DIR/quic_unsupported.list" ;;
    apps|apps.list) echo "$CONFDIR/apps.list" ;;
    home|home_wifi.list) echo "$HOME_FILE" ;;
    *) return 1 ;;
  esac
}

set_conf_param() {   # single-line values only
  local key="$1"
  local val="$2"
  local tmp="$CONFFILE.tmp.$$"
  awk -v k="$key" -v v="$val" '
    BEGIN { d = 0 }
    $0 ~ "^" k "=" { if (!d) { print k "=\"" v "\""; d = 1 } ; next }
    { print }
    END { if (!d) print k "=\"" v "\"" }' "$CONFFILE" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$CONFFILE" || { rm -f "$tmp"; return 1; }
  chmod 0644 "$CONFFILE"
}

# Format: name <TAB> type (builtin|user|import) <TAB> modified (1 if edited builtin differs from original)
list_strategies() {
  local f
  local n
  local kind
  local mod
  for f in "$STRATEGIES_DIR"/*.conf "$USER_STRATEGIES_DIR"/*.conf; do
    [ -f "$f" ] || continue
    basename "$f" .conf
  done | sort -u | while IFS= read -r n; do
    [ -n "$n" ] || continue
    kind=user; mod=0
    if [ -f "$STRATEGIES_DIR/$n.conf" ]; then
      kind=builtin
      if [ -f "$USER_STRATEGIES_DIR/$n.conf" ]; then
        # Reverted edits matching original: drop user copy so reset button disappears.
        if strategy_modified "$n"; then mod=1; else rm -f "$USER_STRATEGIES_DIR/$n.conf"; fi
      fi
    fi
    printf '%s\t%s\t%s\n' "$n" "$kind" "$mod"
  done
  list_imports | while IFS= read -r n; do
    if [ -n "$n" ]; then
      printf 'imp:%s\timport\t0\n' "$n"
    fi
  done
}

# Generate nfqws2.conf for strategy: strategy template + preserved user keys (USER_KEYS in lib/conf.sh).
build_strategy_conf() { # <name> <output_file>
  local raw="${2}.raw.$$.$(rand_hex)"
  render_strategy "$1" > "$raw" 2>/dev/null || { rm -f "$raw"; return 1; }
  [ -s "$raw" ] || { rm -f "$raw"; return 1; }
  if [ -f "$CONFFILE" ]; then merge_user_keys "$raw" "$CONFFILE" > "$2"; else cp -f "$raw" "$2"; fi
  rm -f "$raw"
}

set_strategy() {
  local name="${1:-default}"
  local action="${2:-}"
  local tmp="$STATE_DIR/strat_apply.$$.tmp"
  local args_tmp="$STATE_DIR/strat_args.$$.tmp"
  case "$name" in default) ;; imp:*) strategy_name_ok "${name#imp:}" || { echo "Некорректное имя" >&2; return 1; } ;;
    *) strategy_name_ok "$name" || { echo "Некорректное имя" >&2; return 1; } ;; esac
  if [ "$name" != "default" ] && ! strategy_file "$name" >/dev/null; then
    echo "Стратегия '$name' не найдена" >&2
    return 1
  fi
  local err
  local old_stat_name="${STAT_NAME-}"
  STAT_NAME="$name"
  if ! build_strategy_conf "$name" "$tmp" || ! err=$(validate_conf_file "$tmp" "$args_tmp" 2>&1); then
    STAT_NAME="$old_stat_name"
    echo "Ошибка валидации стратегии '$name': $err" >&2
    rm -f "$tmp" "$args_tmp"
    return 1
  fi
  STAT_NAME="$old_stat_name"
  cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
  if ! mv -f "$tmp" "$CONFFILE"; then
    rm -f "$tmp" "$args_tmp"
    echo "Не удалось обновить конфигурацию" >&2
    return 1
  fi
  chmod 0644 "$CONFFILE"
  if [ -s "$args_tmp" ]; then
    mv -f "$args_tmp" "$ARGS_FILE"
    chmod 0644 "$ARGS_FILE"
  else
    rm -f "$args_tmp"
  fi
  echo "$name" > "$ACTIVE_FILE"
  if [ "$NET_STRATEGY" = "1" ]; then
    save_net_strategy "$name" >/dev/null 2>&1
  fi
  if [ "$action" = "restart" ] && is_running; then
    load_conf >/dev/null 2>&1 || true
    if [ "$name" != "smart" ] && [ -s "$ARGS_FILE" ]; then
      SVC_PREVALIDATED=1 SVC_ARGS_READY=1 sh "$SERVICE" restart || return $?
    else
      SVC_PREVALIDATED=1 sh "$SERVICE" restart || return $?
    fi
  else
    is_running && update_description running
  fi
  echo "Применена стратегия: ${name#imp:}"
}

# 1: active config differs from default strategy installation; 0: matches.
conf_modified() {
  local tmp="$STATE_DIR/conf_cmp.$$"
  local r=1
  if build_strategy_conf "$(get_current_strategy)" "$tmp" && cmp -s "$tmp" "$CONFFILE"; then r=0; fi
  rm -f "$tmp"
  echo "$r"
}

cmd_apply_apps() {
  [ -f "$SERVICE" ] || { echo "Не найден $SERVICE" >&2; return 1; }
  if ! app_mode_active; then
    rm -f "$APP_UIDS_FILE"
    if is_running; then
      sh "$SERVICE" firewall_apply_running >/dev/null 2>&1 || { echo "Не удалось отключить фильтр" >&2; return 1; }
    fi
    echo "Фильтр по приложениям выключен"
    return 0
  fi
  if ! app_features_ok iptables; then
    echo "Ядро не поддерживает xt_owner/xt_CONNMARK — фильтр по приложениям невозможен" >&2
    return 1
  fi
  printf '%s\n' "$(resolve_app_uids)" > "$APP_UIDS_FILE"
  local n=$(app_uid_count)
  if [ "$n" = "0" ]; then
    echo "Ни один пакет из apps.list не сопоставлен с UID (проверьте имена пакетов)" >&2
    return 1
  fi
  if is_running; then
    sh "$SERVICE" firewall_apply_running >/dev/null 2>&1 || { echo "Не удалось применить правила iptables" >&2; return 1; }
    echo "Фильтр по приложениям ($APP_MODE): $n UID"
  else
    echo "Фильтр по приложениям ($APP_MODE): $n UID — правила применятся при запуске службы"
  fi
}

cmd_import_add() { # $1 = name, $2 = path to content file
  local name="$1"
  local src="$2"
  local safe
  local err
  [ -f "$src" ] || { echo "Нет данных для импорта" >&2; return 1; }
  if ! tr -d '\r' < "$src" > "$src.n" || ! mv -f "$src.n" "$src"; then
    rm -f "$src.n"
    return 1
  fi

  if ! is_keenetic_config "$src"; then
    echo "Похоже, это не конфиг nfqws2-keenetic: не нашлось ни одной из переменных NFQWS_ARGS / NFQWS_BASE_ARGS / ISP_INTERFACE / TCP_PORTS и т.п." >&2
    return 1
  fi
  if ! validate_conf "$src" >/dev/null 2>&1; then
    echo "Файл отклонён: $(validate_conf "$src" 2>&1 | head -n1)" >&2
    return 1
  fi

  [ -n "$name" ] || name="import-$(date '+%Y%m%d-%H%M%S' 2>/dev/null)"
  safe=$(import_safe_name "$name")
  [ -n "$safe" ] || safe="import-$(date '+%Y%m%d-%H%M%S' 2>/dev/null)"
  local dst="$IMPORTS_DIR/$safe.conf"
  local n=1
  while [ -f "$dst" ]; do dst="$IMPORTS_DIR/${safe}_$n.conf"; n=$((n + 1)); done
  # Imported strategy normalized to builtin format (see normalize_import);
  if ! normalize_import "$src" > "$dst" || ! grep -q '^NFQWS_ARGS=' "$dst" || ! validate_conf "$dst" >/dev/null 2>&1; then
    rm -f "$dst"
    echo "Не удалось привести конфиг к виду стратегии" >&2
    return 1
  fi
  # Paths are rewritten by normalize_import, so keenetic-style references to the
  # module are fine; anything still outside the module would run foreign Lua as root.
  if ! err=$(conf_trusted_paths_ok "$dst" 2>&1); then
    rm -f "$dst"
    echo "$(M 'Конфиг ссылается за пределы модуля:' 'The config points outside the module:') $err" >&2
    return 1
  fi
  chmod 0644 "$dst"
  echo "$(basename "$dst" .conf)"
# Second line: removed unsupported parameters during import for WebUI display
  local bad
  bad=$(unsupported_opts "$src" | sed 's/^/--/' | tr '\n' ' ' | sed 's/ $//')
  if [ -n "$bad" ]; then
    log_msg "Import «$(basename "$dst" .conf)»: removed parameters not supported in this nfqws2 build: $bad" >/dev/null
    printf 'removed\t%s\n' "$bad"
  fi
}

# A JSON array that actually carries applications. An empty "[]" from a failed
# reflection run must never replace a valid cache: the WebUI would fall back to
# bare package names and lose every name and icon.
apps_json_has_items() { # <json>
  [ -n "$1" ] && printf '%s' "$1" | grep -q '^[[:space:]]*\[' && printf '%s' "$1" | grep -q '"pkg"'
}

cmd_list_apps() {
  local cache="$STATE_DIR/apps_cache.json"
  local refresh=0 check_only=0
  case "${1:-}" in refresh|--refresh|-f) refresh=1 ;; check|--check) check_only=1 ;; esac
  [ -f "$cache" ] || refresh=1
  # schema version: a cache written before multi-user support has no profile
  # fields, so it must be rebuilt once after an update
  [ "$(cat "$cache.version" 2>/dev/null)" = "2" ] || refresh=1

# Auto-verify package cache validity on app install/uninstall
  if [ "$refresh" = "0" ] && [ -s "$cache" ]; then
    local ref
    for ref in /data/system/packages.list /data/system/packages.xml /data/app /data/system/users/userlist.xml; do
      if [ -e "$ref" ] && [ "$ref" -nt "$cache" ] 2>/dev/null; then
        refresh=1
        break
      fi
    done
    if [ "$check_only" = "1" ]; then
      if [ "$refresh" = "0" ]; then
        local sig
        sig=$(stat -c '%Y|%s' "$cache" 2>/dev/null)
        printf 'valid:%s\n' "${sig:-1}"
      else
        printf 'stale\n'
      fi
      return 0
    fi
    if [ "$refresh" = "0" ]; then
      cat "$cache"
      return 0
    fi
  elif [ "$check_only" = "1" ]; then
    printf 'stale\n'
    return 0
  fi

  local target="$MODDIR/bin/pkglist.jar"
  [ -f "$target" ] || target="/data/adb/modules/nfqws2-android/bin/pkglist.jar"

  if [ -f "$target" ] && command -v app_process >/dev/null 2>&1; then
    mkdir -p "$STATE_DIR" 2>/dev/null
    local tmp="$cache.tmp.$$"
    rm -f "$tmp" 2>/dev/null
    CLASSPATH="$target" app_process /system/bin com.deathwatcher.PkgList --out "$tmp" --apps-list "$CONFDIR/apps.list" >/dev/null 2>&1
    # an empty "[]" or truncated JSON from a failed reflection run must not replace a valid cache
    if [ -s "$tmp" ] && grep -q '^\[' "$tmp" 2>/dev/null && grep -q '"pkg"' "$tmp" 2>/dev/null && tail -n 1 "$tmp" | grep -q '^\][[:space:]]*$'; then
      mv -f "$tmp" "$cache" && printf '2\n' > "$cache.version" 2>/dev/null
      cat "$cache"
      return 0
    fi
    rm -f "$tmp" 2>/dev/null

    local out
    out=$(CLASSPATH="$target" app_process /system/bin com.deathwatcher.PkgList --apps-list "$CONFDIR/apps.list" 2>/dev/null)
    if apps_json_has_items "$out"; then
      if printf '%s\n' "$out" > "$tmp" 2>/dev/null && mv -f "$tmp" "$cache"; then
        printf '2\n' > "$cache.version" 2>/dev/null
      else
        rm -f "$tmp"
      fi
      printf '%s\n' "$out"
      return 0
    fi
  fi

  # Preserve existing cache on regeneration failure to retain app names and icons
  if [ -s "$cache" ]; then
    cat "$cache"
    return 0
  fi

# Fallback via pm if cache missing and app_process unavailable
  local PM=pm
  command -v pm >/dev/null 2>&1 || PM=/system/bin/pm
  if command -v "$PM" >/dev/null 2>&1; then
    local users_tsv
    local u
    local is_work
    local u_name
    local p
    local pkgs
    local n=0
    local esc_p
    local esc_un
    users_tsv=$("$PM" list users 2>/dev/null | awk '
      /UserInfo\{/ {
        sub(/^.*UserInfo\{/, "")
        sub(/\}.*$/, "")
        split($0, a, ":")
        id = a[1]; nm = a[2]; fl = tolower(a[3])
        if (id ~ /^[0-9]+$/) {
          # hex bit 0x20 (penultimate hex nibble even/odd check for value 2/3/6/7/a/b/e/f)
          wk = "false"
          if (length(fl) >= 2 && substr(fl, length(fl) - 1, 1) ~ /[2367abef]/) wk = "true"
          else if (nm ~ /Work|Рабочий/) wk = "true"
          if (nm == "") nm = (wk == "true" ? "Рабочий (" id ")" : (id == 0 ? "Личный" : "Пользователь (" id ")"))
          print id "\t" wk "\t" nm
        }
      }')
    [ -n "$users_tsv" ] || users_tsv="$(printf '0\tfalse\tЛичный')"
    local raw_rows
    raw_rows=$(printf '%s\n' "$users_tsv" | while IFS="$(printf '\t')" read -r u is_work u_name; do
      [ -n "$u" ] || continue
      pkgs=$("$PM" list packages -3 --user "$u" 2>/dev/null | sed 's/^package://' | sort)
      if [ -z "$pkgs" ] && [ "$u" = "0" ]; then
        pkgs=$("$PM" list packages -3 2>/dev/null | sed 's/^package://' | sort)
      fi
      [ -n "$pkgs" ] || continue
      printf '%s\n' "$pkgs" | awk -v u="$u" -v wk="$is_work" -v un="$u_name" 'NF { print $0 "\t" u "\t" wk "\t" un }'
    done)
    if [ -n "$raw_rows" ]; then
      printf '%s\n' "$raw_rows" | awk -F'\t' '
        function jclean(s) { gsub(/["\\[:cntrl:]]/, "", s); return s }
        BEGIN { print "[" }
        NF >= 4 {
          p = jclean($1); u = $2; wk = $3; un = jclean($4)
          if (n > 0) printf ",\n"
          printf "  {\"pkg\":\"%s\",\"name\":\"%s\",\"icon\":\"\",\"system\":false,\"userId\":%s,\"userName\":\"%s\",\"isWork\":%s}", p, p, u, un, wk
          n++
        }
        END { print "\n]" }'
    else
      printf '[\n\n]\n'
    fi
  else
    printf '[]\n'
  fi
}

# ---------------------------------------------------------------- telegram-ws updates
# Домены WebSocket-обхода Telegram через Cloudflare (lists/telegram_ws.list)
# из тех же источников, что у teleweb и tg-ws-proxy: списки cfproxy-domains.txt.
# Домены зашифрованы: буквы имени перед .com сдвинуты на длину имени вперёд,
# а .com значит .co.uk (virkgj.com → pclead.co.uk).
# Новые дописываются к списку (прежние остаются).
TGWS_URLS="https://raw.githubusercontent.com/Flowseal/tg-ws-proxy/main/.github/cfproxy-domains.txt
https://raw.githubusercontent.com/spatiumstas/tg-ws-proxy-go/main-go/.github/cfproxy-domains.txt
https://raw.githubusercontent.com/nikitos4683/nzapret/nztg/.github/cfproxy-domains.txt"
tgws_decode() { # stdin: строки списка -> имена .co.uk
  tr -d '\r' | tr 'A-Z' 'a-z' | awk '
    BEGIN { ab = "abcdefghijklmnopqrstuvwxyz" }
    { s = $1; sub(/^\.+/, "", s); sub(/\.+$/, "", s) }
    s == "" || s ~ /^#/ { next }
    s !~ /\.com$/ { if (s ~ /^[a-z0-9.-]+\.[a-z]+$/) print s; next }
    {
      b = substr(s, 1, length(s) - 4); n = 0
      for (i = 1; i <= length(b); i++) if (index(ab, substr(b, i, 1))) n++
      out = ""
      for (i = 1; i <= length(b); i++) {
        c = substr(b, i, 1); k = index(ab, c)
        if (k) { k = ((k - 1 - n) % 26 + 26) % 26; c = substr(ab, k + 1, 1) }
        out = out c
      }
      if (out ~ /^[a-z0-9-]+$/) print out ".co.uk"
    }'
}
cmd_tgws_update() {
  local f="$LISTS_DIR/telegram_ws.list"
  local tool
  local kind
  local bin
  local tmp
  local u
  local n=0
  local got=0
  local add
  [ -f "$f" ] || { echo "Нет списка telegram_ws.list" >&2; return 1; }
  [ "$(cat "$SMART_NET_FILE" 2>/dev/null)" = offline ] && { echo "Нет сети" >&2; return 1; }
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  tmp="$STATE_DIR/tgws.$$"; : > "$tmp"
  for u in $TGWS_URLS; do
    if [ "$kind" = curl ]; then
      "$bin" -s -f -m 15 "$u" -o "$tmp.one" 2>/dev/null </dev/null
    elif [ -x "$HELPER_BIN" ]; then
      "$HELPER_BIN" -fetch "$u" -resolve "${PROBE_DNS:-1.1.1.1}" -o "$tmp.one" >/dev/null 2>&1 </dev/null
    fi
    [ -s "$tmp.one" ] && { got=$((got + 1)); tgws_decode < "$tmp.one" >> "$tmp"; }
    rm -f "$tmp.one"
  done
  date +%s > "$STATE_DIR/tgws_updated"
  if [ "$got" = 0 ]; then rm -f "$tmp"; log_msg "Домены Telegram через Cloudflare: источники не ответили — список прежний" >/dev/null; echo 0; return 0; fi
  add=$(awk 'NR == FNR { sub(/#.*/, ""); gsub(/[[:space:]]/, ""); if ($0 != "") have[$0] = 1; next }
    !($1 in have) && !seen[$1]++ { print $1 }' "$f" "$tmp")
  rm -f "$tmp"
  if [ -n "$add" ]; then
    ensure_eol "$f"
    printf '%s\n' "$add" >> "$f"
    n=$(printf '%s\n' "$add" | grep -c .)
    log_msg "Домены Telegram через Cloudflare: новых $n ($(printf '%s' "$add" | tr '\n' ' '))" >/dev/null
    is_running && sh "$SERVICE" reload >/dev/null 2>&1
  fi
  echo "$n"
}

# ---------------------------------------------------------------- list updates
# Pending updates from module installer for user-modified lists
cmd_list_update() { # <list_name>
  local f
  local p
  f=$(list_file "$1") || { echo "Неизвестный список" >&2; return 1; }
  p="$LISTS_PENDING_DIR/${f##*/}"
  [ -f "$p" ] || { echo "Обновления для ${f##*/} нет" >&2; return 1; }
  cp -f "$p" "$f" || { echo "Не удалось обновить ${f##*/}" >&2; return 1; }
  chmod 0644 "$f"
  rm -f "$p"
  reload_after_change
  echo OK
}

_finalize_list_save() { # <list_name> <file_path>
  chmod 0644 "$2" 2>/dev/null || true
  rm -f "$LIST_COUNTS_CACHE" 2>/dev/null
  # User adopted new version: clear pending notification
  cmp -s "$2" "$LISTS_PENDING_DIR/${2##*/}" 2>/dev/null && rm -f "$LISTS_PENDING_DIR/${2##*/}"
  case "$1" in apps|apps.list) cmd_apply_apps; return $? ;; esac
  case "$1" in home|home_wifi.list)
    sh "$SERVICE" home_check >/dev/null 2>&1 || return 1
    echo OK; return 0 ;;
  esac
  reload_after_change; echo OK
}

# ---------------------------------------------------------------- lint-lists
# Entries the engine will silently ignore or read differently than the user
# expects: a wildcard, a URL with a scheme or path, a duplicate, a domain already
# covered by a parent entry, or a domain that sits in an include and an exclude
# list at once.
lint_lists() { # prints <severity>\t<list>\t<message>; returns the error count
  local l
  local f
  local payload
  local out=""
  local errn=0
  local allowpath
  for l in user exclude auto probe_hosts; do
    f="$LISTS_DIR/$l.list"
    [ -s "$f" ] || continue
    # probe lists hold host/path pairs for the availability checks, so a path is
    # fine there and only bypass lists must be bare names
    allowpath=0
    [ "$l" = probe_hosts ] && allowpath=1
    payload=$(awk -v list="$l" -v allowpath="$allowpath" '
      function err(msg) { print "error\t" list "\t" msg }
      function warn(msg) { print "warn\t" list "\t" msg }
      function covered(d,   p) {
        p = d
        while (sub(/^[^.]+\./, "", p)) if (p in seen) return 1
        return 0
      }
      { line = $0
        sub(/\r$/, "", line)
        gsub(/^[ \t]+|[ \t]+$/, "", line)
        if (line == "" || line ~ /^#/) next
        neg = 0
        if (line ~ /^!/) {
          if (list == "user") {
            neg = 1
            sub(/^!/, "", line)
          } else {
            err("«" line "»: префикс «!» поддерживается только в user.list"); next
          }
        }
        if (line ~ /\*/) { err("«" line "»: «*» nfqws2 не поддерживает — поддомены учитываются сами"); next }
        if (!allowpath) {
          if (line ~ /^[a-z]+:\/\// || line ~ /\//) { err("«" line "»: нужно только имя сайта, без схемы и пути"); next }
          if (line ~ /:/) { err("«" line "»: домен с портом не поддерживается, уберите порт"); next }
        } else {
          sub(/\/.*$/, "", line)
        }
        low = tolower(line)
        if (low ~ /[^a-z0-9._-]/) { err("«" (neg ? "!" : "") line "»: недопустимые символы в имени"); next }
        if (!(low ~ /\./)) { err("«" (neg ? "!" : "") line "»: нет точки — это не домен"); next }
        if (neg) {
          if (low in seen_neg) { warn("«!" line "»: дубликат"); next }
          if (low in seen) { warn("«!" line "»: есть и как «!" low "», и как «" low "» в " list ".list") }
          seen_neg[low] = 1
        } else {
          if (low in seen) { warn("«" line "»: дубликат"); next }
          if (low in seen_neg) { warn("«" line "»: есть и как «" low "», и как «!" low "» в " list ".list") }
          if (!allowpath && covered(low)) { warn("«" line "»: уже покрыт записью родительского домена"); next }
          seen[low] = 1
        }
      }' "$f")
    if [ -n "$payload" ]; then out="$out$payload
"; fi
  done

  # the same domain in an include and an exclude list cancels out
  local u="$LISTS_DIR/user.list"
  local e="$LISTS_DIR/exclude.list"
  if [ -s "$u" ] && [ -s "$e" ]; then
    payload=$(awk '
      NR == FNR { sub(/\r$/, ""); gsub(/^[ \t]+|[ \t]+$/, ""); if ($0 != "" && $0 !~ /^#/) inc[tolower($0)] = 1; next }
      { line = $0; sub(/\r$/, "", line); gsub(/^[ \t]+|[ \t]+$/, "", line)
        if (line == "" || line ~ /^#/) next
        if (tolower(line) in inc) print "warn\tсписки\t«" line "»: есть и в user.list, и в exclude.list — исключение побеждает"
      }' "$u" "$e")
    if [ -n "$payload" ]; then out="$out$payload
"; fi
  fi

  [ -n "$out" ] && printf '%s' "$out"
  errn=$(printf '%s' "$out" | grep -c '^error' 2>/dev/null || true)
  [ "${errn:-0}" -gt 0 ] && return 1
  return 0
}

cmd_lint_lists() {
  local out
  local rc
  out=$(lint_lists)
  rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  [ "$rc" -eq 0 ]
}

# Warn user if reload failed after writing list to disk
reload_after_change() {
  is_running || return 0
  sh "$SERVICE" reload >/dev/null 2>&1 && return 0
  echo "Списки сохранены, но служба их не перечитала — перезапустите вручную" >&2
}
