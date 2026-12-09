#!/system/bin/sh
# lib/ctl/logs.sh — logs
# Log retrieval and redaction, log summaries, safe backup archive creation
# and inspection, and configuration/state restore.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# Error lines classified by WebUI errors filter
ERR_RE='ошибк|не удал|не запуст|упал|не активен|отсутству|отклон|error|fail|fatal|denied|refused|cannot|could not|unable'

cmd_get_logs() { # <source> <lines> [errors]
  local n="${2:-100}"
  local f
  case "$n" in ''|*[!0-9]*) n=100 ;; esac
  [ "$1" = "summary" ] && { cmd_log_summary; return; }
  case "$1" in
    nfqws) f="$NFQWS_LOG" ;; debug) f="$LOG_DIR/nfqws2-debug.log" ;; auto) f="$LOG_DIR/auto.log" ;;
    args) f="$ARGS_FILE" ;; *) f="$SERVICE_LOG" ;;
  esac
  if [ ! -s "$f" ]; then echo "$(M '(пусто)' '(empty)')"; return 0; fi
  if [ "$3" = "errors" ]; then
    grep -iE "$ERR_RE" "$f" | tail -n "$n" | grep . || echo "$(M '(ошибок нет)' '(no errors)')"
  else
    tail -n "$n" "$f"
  fi
}

# Summary statistics table: type (ok|warn|fail|info) <TAB> title <TAB> details
cmd_log_summary() {
  local svc="$SERVICE_LOG"
  local auto="$LOG_DIR/auto.log"
  local L="${NFQWS_LANG:-ru}"
  if [ -s "$svc" ]; then
    awk -v L="$L" '
      function T(ru, en) { return L == "en" ? en : ru }
      function ts(line,   e) { e = index(line, "]"); return (substr(line, 1, 1) == "[" && e) ? substr(line, 2, e - 2) : "" }
      function msg(line,   e) { e = index(line, "] "); return (substr(line, 1, 1) == "[" && e) ? substr(line, e + 2) : line }
      /nfqws2 (запущен|started)/              { last_start = ts($0); m = msg($0); pid = ""; if (match(m, /PID [0-9]+/)) pid = substr(m, RSTART, RLENGTH); last_ev = "start" }
      /nfqws2 (остановлен|stopped)/           { last_stop = ts($0); last_ev = "stop" }
      /(обход приостановлен|bypass paused)/   { last_pause = ts($0); last_ev = "pause"; pmsg = msg($0) }
      /watchdog: nfqws2 (упал|не активен|is inactive)/ { crash++; last_crash = ts($0) }
      /netwatch: (сеть изменилась|network changed)/ { net++ }
      /(правила iptables сброшены системой|watchdog: iptables rules flushed by system)/ { lost++ }
      /(Ошибка|не удался|Не удалось|Error|failed|Failed)/ { err++; last_err = msg($0); last_err_ts = ts($0) }
      END {
        if (last_ev == "start") printf "ok\t%s\t%s\n", T("nfqws2 запущен", "nfqws2 started"), last_start (pid != "" ? " · " pid : "")
        else if (last_ev == "stop") printf "info\t%s\t%s\n", T("nfqws2 остановлен", "nfqws2 stopped"), last_stop
        else if (last_ev == "pause") printf "info\t%s\t%s\n", (pmsg ~ /(Активен VPN|Включён VPN|VPN active)/ ? T("Пауза: активен VPN", "Paused: VPN active") : T("Пауза в домашней Wi-Fi", "Paused on home Wi-Fi")), last_pause
        if (crash) printf "warn\t%s\t%s\n", T("Автоперезапусков: ", "Automatic restarts: ") crash, T("последний ", "last ") last_crash
        if (net) printf "info\t%s\t%s\n", T("Пересборок правил при смене сети: ", "Rule rebuilds on network change: ") net, ""
        if (lost) printf "info\t%s\t%s\n", T("Правила восстановлены после сброса системой: ", "Rules restored after a system reset: ") lost, ""
        if (err) printf "fail\t%s\t%s\n", T("Ошибок в журнале: ", "Errors in the log: ") err, last_err_ts " · " last_err
        else printf "ok\t%s\t%s\n", T("Ошибок в журнале службы нет", "No errors in the service log"), ""
      }' "$svc"
  else
    printf 'info\t%s\t\n' "$(M 'Журнал службы пуст' 'Service log is empty')"
  fi
  if [ -s "$auto" ]; then
# nfqws2 log format: [date : ]host : profile N (name) : client ... : proto ... : event
    awk -F ' : ' -v L="$L" '
      function T(ru, en) { return L == "en" ? en : ru }
      {
        i = 1; when = ""
        if ($1 ~ /^[0-9][0-9]\.[0-9][0-9]\.[0-9]+ [0-9:]+$/) { when = $1; i = 2 }
        host = $i
        if (host !~ /\./ || host ~ / /) next
        ev = $NF
        if (ev ~ /^fail counter [0-9]+\/[0-9]+/) { split(substr(ev, 14), c, " "); cnt[host] = c[1]; seen[host] = when }
        else if (ev ~ /^adding to /) { n++; add_host[n] = host; add_when[n] = when; added[host] = 1 }
        else if (ev ~ /website is working/) { ok++; delete cnt[host] }
      }
      END {
        if (n) printf "info\t%s\t\n", T("Добавлено в auto.list: ", "Added to auto.list: ") n
        shown = 0
        for (k = n; k >= 1 && shown < 15; k--) {
          h = add_host[k]; if (h in printed) continue; printed[h] = 1; shown++
          printf "ok\t%s\t%s\n", h, T("добавлен в auto.list", "added to auto.list") (h in cnt ? " · " cnt[h] : "") (add_when[k] != "" ? " · " add_when[k] : "")
        }
        for (h in cnt) if (!(h in added)) printf "warn\t%s\t%s\n", h, T("неудачных попыток ", "failed attempts ") cnt[h] (seen[h] != "" ? " · " seen[h] : "")
        if (ok) printf "info\t%s\t\n", T("Сайтов заработало после сбоев: ", "Sites recovered after failures: ") ok
        nc = 0; for (h in cnt) nc++
        if (!n && !ok && !nc) printf "info\t%s\t\n", T("Автообучение пока ничего не нашло", "Auto-learning has found nothing yet")
      }' "$auto"
  else
    printf 'info\t%s\t\n' "$(M 'Журнал автообучения пуст' 'Auto-learning log is empty')"
  fi
}

BACKUP_DIR="${NFQWS_BACKUP_DIR:-/sdcard/Download}"
tar_cmd() {
  if command -v tar >/dev/null 2>&1; then tar "$@"; else busybox tar "$@"; fi
}
validate_target_dir() { # <dir>
  local d="$1"
  case "$d" in
    /) ;;
    *) while [ "${d%/}" != "$d" ] && [ -n "${d%/}" ]; do d="${d%/}"; done ;;
  esac
  if [ -z "$d" ] || [ ! -d "$d" ]; then
    if [ -n "$1" ]; then
      echo "$(M "Папка не существует или в неё нельзя записать: $1" "Folder does not exist or cannot be written to: $1")" >&2
    else
      echo "$(M 'Папка не существует или в неё нельзя записать' 'Folder does not exist or cannot be written to')" >&2
    fi
    return 1
  fi
  local tf
  tf="$d/.nfqws_wtest_$$"
  if ! (touch "$tf" 2>/dev/null && rm -f "$tf" 2>/dev/null); then
    echo "$(M "Папка не существует или в неё нельзя записать: $d" "Folder does not exist or cannot be written to: $d")" >&2
    return 1
  fi
  return 0
}

# A backup archive comes from /sdcard/Download (any app may write there) and the
# module runs as root, so tar is never allowed to write to the filesystem: only
# the members this module puts into a backup are accepted, and their contents
# are copied out one by one to a private directory under the allowlisted name.
# Path traversal, links, devices and ownership then do not apply at all.
_backup_member_ok() { # <member name with a leading "./" stripped>
  case "$1" in
    ''|*..*) return 1 ;;
    BACKUP|nfqws2.conf|apps.list|home_wifi.list|active_strategy|ui.json) return 0 ;;
    lists/*.list|strategies/*.conf|imports/*.conf)
      case "$1" in lists/*/*|strategies/*/*|imports/*/*) return 1 ;; esac
      return 0 ;;
  esac
  return 1
}

# 0 = unpacked, 1 = unreadable archive, 2 = members not on the allowlist
_backup_unpack() { # <archive> <dest dir>
  local arc="$1"
  local dst="$2"
  local list raw name norm_list="" n=0
  list=$(tar_cmd -tf "$arc" 2>/dev/null) || return 1
  [ -n "$list" ] || return 1
  while IFS= read -r raw; do
    name="$raw"
    case "$name" in ./*) name="${name#./}" ;; esac
    case "$name" in ''|.|lists|lists/|strategies|strategies/|imports|imports/) continue ;; esac
    _backup_member_ok "$name" || return 2
    n=$((n + 1))
    [ "$n" -le 2000 ] || return 2
    norm_list="${norm_list}${name}
"
    case "$name" in */*) mkdir -p "$dst/${name%/*}" 2>/dev/null || return 1 ;; esac
    tar_cmd -xOf "$arc" "$raw" > "$dst/$name" 2>/dev/null || return 1
  done <<EOF
$list
EOF
  # Check duplicates AFTER leading "./" normalization so ./nfqws2.conf and nfqws2.conf collide
  printf '%s' "$norm_list" | awk 'seen[$0]++ { exit 1 }' || return 2
  return 0
}

redact_sensitive_file() { # <file> — sanitize secrets/tokens before export
  local rf="$1"
  [ -f "$rf" ] || return 0
  sed -i \
    -e 's/secret=[^ :;,"]*/secret=[REDACTED]/g' \
    -e 's/private_key=[^ :;,"]*/private_key=[REDACTED]/g' \
    -e 's/preshared_key=[^ :;,"]*/preshared_key=[REDACTED]/g' \
    -e 's/token=[^ :;,"]*/token=[REDACTED]/g' \
    -e 's/password=[^ :;,"]*/password=[REDACTED]/g' \
    "$rf" 2>/dev/null || true
}

cmd_export_logs() { # [target_dir]
  local dest_dir="${1:-$BACKUP_DIR}"
  validate_target_dir "$dest_dir" || return 1

  local tmp="$STATE_DIR/export_logs.$$"
  local name="nfqws2-logs-$(date '+%Y%m%d-%H%M%S').tar"
  local out_file="$dest_dir/$name"
  local _exp_done=0
  trap '[ "$_exp_done" = 1 ] || rm -f "$out_file"; rm -rf "$tmp"' EXIT
  trap 'trap - EXIT; [ "$_exp_done" = 1 ] || rm -f "$out_file"; rm -rf "$tmp"; exit 130' INT TERM
  rm -rf "$tmp"; mkdir -p "$tmp" 2>/dev/null || { trap - EXIT INT TERM; return 1; }
  cp -f "$LOG_DIR"/* "$tmp"/ 2>/dev/null
  cp -f "$ARGS_FILE" "$tmp/last.args" 2>/dev/null
  cmd_doctor > "$tmp/doctor.txt" 2>&1
  iptables-save -t mangle 2>/dev/null | grep -i nfqws > "$tmp/iptables-nfqws.txt"
  # Rule counters and NFQUEUE state indicate whether traffic reaches nfqws2
  {
    for c in $IPT_GROUP_POST $IPT_GROUP_PRE $IPT_GROUP_QOUT $IPT_GROUP_QIN; do
      echo "== iptables -t mangle -L $c -v -n"; iptables -w -t mangle -L "$c" -v -n -x 2>&1
    done
    echo "== ip6tables -t mangle -L $IPT_GROUP_POST -v -n"; ip6tables -w -t mangle -L $IPT_GROUP_POST -v -n -x 2>&1
    echo "== nfnetlink_queue"; cat "${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue" 2>&1
    echo "== ip route"; ip route 2>&1; ip -6 route 2>&1 | head -n 20
  } > "$tmp/counters.txt" 2>&1

  local lf
  for lf in "$tmp"/*; do
    [ -f "$lf" ] && redact_sensitive_file "$lf"
  done

  if (cd "$tmp" && tar_cmd -cf "$out_file" .) 2>/dev/null; then
    _exp_done=1
    printf '%s\t%s\t' "$name" "$out_file"
    b64e < "$out_file" | tr -d '\r\n'
    printf '\n'
    # log exports are regenerable snapshots: keep the newest 10. Backups are the
    # user's own copies and are never deleted here
    ls -1t "$dest_dir"/nfqws2-logs-*.tar 2>/dev/null | tail -n +11 | while IFS= read -r old; do rm -f "$old"; done
    rm -rf "$tmp"
    trap - EXIT INT TERM
  else
    rm -rf "$tmp" "$out_file"
    trap - EXIT INT TERM
    echo "$(M 'Не удалось создать архив логов' 'Failed to create log archive')" >&2
    return 1
  fi
}

# ---------------------------------------------------------------- backup
# Download archive: config, user lists, apps.list, home nets, strategy edits, imports, ui.json
BACKUP_LISTS="user exclude ipset ipset_exclude auto probe_hosts probe_ru tcp16 probe_dns probe_tg probe_bench"
cmd_backup_create() { # [ui.json in base64] [target_dir]
  local ui_data=""
  local dest_dir=""
  if [ -n "${1:-}" ]; then
    case "$1" in
      /*) dest_dir="$1" ;;
      *) ui_data="$1" ;;
    esac
  fi
  if [ -n "${2:-}" ]; then
    dest_dir="$2"
  fi
  dest_dir="${dest_dir:-$BACKUP_DIR}"
  validate_target_dir "$dest_dir" || return 1

  local tmp="$STATE_DIR/backup.$$"
  local name="nfqws2-backup-$(date '+%Y%m%d-%H%M%S').tar"
  local f
  local _bak_done=0
  trap '[ "$_bak_done" = 1 ] || rm -f "$dest_dir/$name"; rm -rf "$tmp"' EXIT
  trap 'trap - EXIT; [ "$_bak_done" = 1 ] || rm -f "$dest_dir/$name"; rm -rf "$tmp"; exit 130' INT TERM
  rm -rf "$tmp"; mkdir -p "$tmp/lists" "$tmp/strategies" "$tmp/imports" || { trap - EXIT INT TERM; return 1; }
  printf 'nfqws2-backup 1\n%s\n' "$(sed -n 's/^version=//p' "$MODDIR/module.prop" | head -n1)" > "$tmp/BACKUP"
  cp -f "$CONFFILE" "$tmp/nfqws2.conf" 2>/dev/null
  for f in $BACKUP_LISTS; do cp -f "$LISTS_DIR/$f.list" "$tmp/lists/" 2>/dev/null; done
  cp -f "$CONFDIR/apps.list" "$tmp/" 2>/dev/null
  cp -f "$HOME_FILE" "$tmp/" 2>/dev/null
  cp -f "$ACTIVE_FILE" "$tmp/" 2>/dev/null
  cp -f "$USER_STRATEGIES_DIR"/*.conf "$tmp/strategies/" 2>/dev/null
  cp -f "$IMPORTS_DIR"/*.conf "$tmp/imports/" 2>/dev/null
  if [ -n "$ui_data" ]; then
    if ! b64d "$ui_data" > "$tmp/ui.json"; then
      rm -rf "$tmp"
      trap - EXIT INT TERM
      echo "$(M 'Некорректные данные интерфейса' 'Invalid UI state data')" >&2
      return 1
    fi
  fi
  if ! (cd "$tmp" && tar_cmd -cf "$dest_dir/$name" .) 2>/dev/null; then
    rm -rf "$tmp" "$dest_dir/$name"
    trap - EXIT INT TERM
    echo "$(M 'Не удалось создать архив' 'Failed to create archive')" >&2
    return 1
  fi
  _bak_done=1
  rm -rf "$tmp"
  trap - EXIT INT TERM
  printf '%s\t%s\t' "$name" "$dest_dir/$name"
  b64e < "$dest_dir/$name" | tr -d '\r\n'
  printf '\n'
}
cmd_backup_list() { # [target_dir]
  local dir="${1:-$BACKUP_DIR}"
  [ -d "$dir" ] || return 0
  ls -1t "$dir"/nfqws2-backup-*.tar 2>/dev/null | while IFS= read -r f; do
    printf '%s\t%s\n' "${f##*/}" "$(wc -c < "$f" 2>/dev/null | tr -d ' ')"
  done
}
# A restored conf is installed and executed as root, so it must be non-empty,
# valid shell data, a valid config, and must not point nfqws2 at Lua outside
# the module.
_restore_conf_ok() { # <conf>
  [ -s "$1" ] || return 1
  sh -n "$1" >/dev/null 2>&1 && validate_conf "$1" >/dev/null 2>&1 && conf_trusted_paths_ok "$1" >/dev/null 2>&1
}

_apply_restored_backup() { # <tmp dir>
  local tmp="$1"
  local f
  local as
  local err
  if [ -f "$tmp/nfqws2.conf" ]; then
    if ! _restore_conf_ok "$tmp/nfqws2.conf" || ! err=$(validate_conf_file "$tmp/nfqws2.conf" 2>&1); then
      rm -rf "$tmp"
      echo "Конфиг в архиве не прошёл проверку${err:+: $err}" >&2
      return 1
    fi
    cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
    cp -f "$tmp/nfqws2.conf" "$CONFFILE" && chmod 0644 "$CONFFILE"
  fi
  for f in $BACKUP_LISTS; do
    [ -f "$tmp/lists/$f.list" ] && cp -f "$tmp/lists/$f.list" "$LISTS_DIR/$f.list" && chmod 0644 "$LISTS_DIR/$f.list"
  done
  [ -f "$tmp/apps.list" ] && cp -f "$tmp/apps.list" "$CONFDIR/apps.list"
  [ -f "$tmp/home_wifi.list" ] && cp -f "$tmp/home_wifi.list" "$HOME_FILE"
  for f in "$tmp"/strategies/*.conf; do [ -f "$f" ] && strategy_name_ok "${f##*/}" && _restore_conf_ok "$f" && validate_strategy_blob_references "$f" >/dev/null 2>&1 && cp -f "$f" "$USER_STRATEGIES_DIR/"; done
  for f in "$tmp"/imports/*.conf; do [ -f "$f" ] && strategy_name_ok "${f##*/}" && _restore_conf_ok "$f" && cp -f "$f" "$IMPORTS_DIR/"; done
  if [ -f "$tmp/active_strategy" ]; then
    as=$(head -n 1 "$tmp/active_strategy" 2>/dev/null | tr -d '\r\n')
    if [ "$as" != "default" ]; then
      # A name that does not resolve (renamed, or skipped above) would leave the
      # service unable to start, so fall back to the built-in default.
      if ! strategy_name_ok "${as#imp:}"; then
        as=default
      elif ! strategy_file "$as" >/dev/null 2>&1; then
        as=default
      fi
    fi
    printf '%s\n' "$as" > "$ACTIVE_FILE"
  fi
  [ -s "$tmp/ui.json" ] && b64e < "$tmp/ui.json" | tr -d '\n'
  echo
  rm -rf "$tmp"
  load_conf >/dev/null 2>&1
  app_mode_active && printf '%s\n' "$(resolve_app_uids)" > "$APP_UIDS_FILE"
  if is_running; then sh "$SERVICE" restart >/dev/null 2>&1 || echo "Копия восстановлена, но служба не перезапустилась" >&2; fi
  return 0
}
_restore_from_archive() { # <archive> -> stdout: ui.json in base64 (if present)
  local arc="$1"
  local tmp="$STATE_DIR/restore.$$"
  local rc=0
  trap 'rm -rf "$tmp" "$arc"' EXIT
  trap 'trap - EXIT; rm -rf "$tmp" "$arc"; exit 130' INT TERM
  rm -rf "$tmp"; mkdir -p "$tmp" || { rm -f "$arc"; trap - EXIT INT TERM; return 1; }
  _backup_unpack "$arc" "$tmp"
  rc=$?
  rm -f "$arc"
  if [ "$rc" != 0 ]; then
    rm -rf "$tmp"
    trap - EXIT INT TERM
    if [ "$rc" = 2 ]; then
      echo "$(M 'Архив содержит недопустимые файлы' 'The archive contains entries that are not allowed')" >&2
    else
      echo "Это не резервная копия nfqws2" >&2
    fi
    return 1
  fi
  if ! grep -q '^nfqws2-backup ' "$tmp/BACKUP" 2>/dev/null; then
    rm -rf "$tmp"; trap - EXIT INT TERM; echo "Это не резервная копия nfqws2" >&2; return 1
  fi
  _apply_restored_backup "$tmp" || rc=$?
  trap - EXIT INT TERM
  return $rc
}
cmd_backup_restore() { # <filename in Download> -> stdout: ui.json in base64 (if present)
  local name="$1"
  local arc="$STATE_DIR/restore.$$.tar"
  case "$name" in nfqws2-backup-*.tar) ;; *) echo "Некорректное имя архива" >&2; return 1 ;; esac
  case "$name" in */*) echo "Некорректное имя архива" >&2; return 1 ;; esac
  [ -f "$BACKUP_DIR/$name" ] || { echo "Архив не найден" >&2; return 1; }
  # validate and unpack one private copy: Download is writable by other apps
  rm -f "$arc"
  cp -f "$BACKUP_DIR/$name" "$arc" 2>/dev/null || { rm -f "$arc"; echo "$(M 'Не удалось прочитать архив' 'Failed to read the archive')" >&2; return 1; }
  _restore_from_archive "$arc"
}
cmd_backup_restore_b64() { # <base64 tar data> -> stdout: ui.json in base64 (if present)
  local arc="$STATE_DIR/restore.$$.tar"
  [ -n "$1" ] || { echo "Пустые данные архива" >&2; return 1; }
  rm -f "$arc"
  b64d "$1" > "$arc" 2>/dev/null
  _restore_from_archive "$arc"
}
