#!/system/bin/sh
# lib/ctl/lint.sh — lint
# Static strategy/config validation (lint) and system health diagnostics (doctor).
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# ---------------------------------------------------------------- lint
# Mistakes --dry-run cannot see: it does not start Lua. Exactly this class was
# found by hand once — fool=ts (a masking *name*, not a function), fake without
# a blob, a step from a file that is not loaded through --lua-init, strategy
# numbers without an orchestrator.

# Prints findings as <severity>\t<where>\t<message>; returns the error count.
lint_config() { # <conffile>
  local target="$1"
  local v_err
  local args
  local d
  [ -f "$target" ] || { echo "Файл не найден: $target" >&2; return 1; }
  if ! v_err=$(validate_conf "$target" 2>&1); then
    echo "Конфиг отклонён: $v_err" >&2
    return 1
  fi
  if ! v_err=$(conf_trusted_paths_ok "$target" 2>&1); then
    echo "$(M 'Путь вне модуля в параметрах nfqws2:' 'Path outside the module in nfqws2 arguments:') $v_err" >&2
    return 1
  fi
  args=$( ( export CONFDIR MODDIR; . "$target" >/dev/null 2>&1 || exit 1; set_defaults; _startup_args ) 2>/dev/null ) || {
    echo "Конфиг не читается: $target" >&2; return 1; }

  d="$STATE_DIR/lint.$$"
  trap 'rm -rf "$d"' EXIT
  trap 'trap - EXIT; rm -rf "$d"; exit 130' INT TERM
  rm -rf "$d"; mkdir -p "$d" || { trap - EXIT INT TERM; return 1; }

  print_safe "$args" | tr ' ' '\n' | sed -n 's/^--lua-init=@//p' | grep -v '^$' > "$d/lua"
  print_safe "$args" | tr ' ' '\n' | sed -n 's/^--blob=\([^:]*\):.*/\1/p' | grep -v '^$' > "$d/blobs"
  : > "$d/funcs"; : > "$d/used"
  if [ -s "$d/lua" ]; then
    local lf
    while IFS= read -r lf; do
      [ -f "$lf" ] || continue
      grep -h -o '^function [A-Za-z0-9_]*' "$lf" 2>/dev/null
    done < "$d/lua" | sed 's/^function //' | sort -u > "$d/funcs"
    while IFS= read -r lf; do
      [ -f "$lf" ] || continue
      cat "$lf" 2>/dev/null
    done < "$d/lua" | awk '
      /^function [A-Za-z0-9_]+\(/ { fn = $2; sub(/\(.*/, "", fn); next }
      /^end[ \t]*$/ { fn = ""; next }
      fn != "" {
        s = $0
        while (match(s, /(arg|fooling_options|ipid_options|reconstruct_options)\.[A-Za-z0-9_]+/)) {
          split(substr(s, RSTART, RLENGTH), pp, ".")
          print pp[2]
          s = substr(s, RSTART + RLENGTH)
        }
      }' | sort -u > "$d/used"
  fi
  print_safe "$args" > "$d/args"

  # the smart orchestrator reads strategy=N itself, so the tags are meaningful
  # there even without circular
  local smart=0
  grep -q 'zapret-smart\.lua' "$d/lua" 2>/dev/null && smart=1

  # a file, not a pipe: the catalogs and the argument string are fed to awk
  # together, and a pipe here deadlocks on this project's test machines
  {
    echo '##FUNCS'; cat "$d/funcs"
    echo '##USED';  cat "$d/used"
    echo '##BLOBS'; cat "$d/blobs"
    echo '##ARGS';  cat "$d/args"; echo
  } > "$d/catalog"
  awk -v smart="$smart" '
    # standard engine arguments that never appear as arg.X in the lua sources,
    # plus the blobs the engine itself provides (nfqws.c load_const_blob_to_collection)
    BEGIN {
      split("payload dir nodrop final ipfrag ipfrag_pos ipfrag_pos_udp ipfrag_disorder tcp_md5 datanoack badsum badseq md5sig fool", std, " ")
      for (i in std) known[std[i]] = 1
      split("fake_default_tls fake_default_http fake_default_quic", bstd, " ")
      for (i in bstd) builtin_blob[bstd[i]] = 1
      pidx = 0
    }
    section == "" { }
    /^##FUNCS$/ { section = "funcs"; next }
    /^##USED$/  { section = "used";  next }
    /^##BLOBS$/ { section = "blobs"; next }
    /^##ARGS$/  { section = "args";  next }
    section == "funcs" { if ($0 != "") { funcs[$0] = 1; nfuncs++ } next }
    section == "used"  { if ($0 != "") { used[$0] = 1; nused++ } next }
    section == "blobs" { if ($0 != "") blobs[$0] = 1; next }
    section == "args"  { args = args $0; next }
    function err(where, msg) { print "error\t" where "\t" msg; errors++ }
    function warn(where, msg) { print "warn\t" where "\t" msg }
    function info(where, msg) { print "info\t" where "\t" msg }
    function flush() {
      if (pidx == 0 && !pdesync && !pfilter && !ptarget) return
      if (pdesync == 0) warn("профиль " pidx, "нет ни одного --lua-desync: перехватывает трафик, но ничего не делает")
      if (!pfilter) warn("профиль " pidx, "нет фильтров --filter-tcp/udp/l7: подходит для любого трафика")
      pnofilter[pidx] = (!pfilter && !ptarget)
      if (pstrats > 0) {
        # inert tags are a note, not a fault: presets keep them as a reminder of
        # the variant pairing they came from
        if (!porch && !smart) info("профиль " pidx, "strategy=N без --lua-desync=circular (или learn): номера ни на что не влияют")
        # the numbers must be 1..N without gaps; equal numbers may repeat when
        # several steps share one strategy
        nu = 0
        for (fi in seen) nu++
        for (fi = 1; fi <= nu; fi++) if (!(fi in seen)) { bad = bad " " fi }
        if (bad != "") err("профиль " pidx, "номера strategy должны идти подряд с 1, нет:" bad)
        split("", seen); bad = ""
      }
      pdesync = 0; pfilter = 0; ptarget = 0; pstrats = 0; porch = 0
    }
    END {
      # trailing tokens always form a profile
      pidx++
      n = split(args, t, " ")
      for (i = 1; i <= n; i++) {
        tok = t[i]
        if (tok == "") continue
        if (tok == "--new") { flush(); pidx++; continue }
        if (tok ~ /^--filter-(tcp|udp)(=|$)/) {
          pfilter = 1
          fval = tok; sub(/^--filter-(tcp|udp)=?/, "", fval)
          fname = tok; sub(/=.*/, "", fname)
          if (fval == "" || fval ~ /(^,|,$|,,)/) {
            err(fname, "некорректный список портов «" fval "» (пустой элемент или лишняя запятая)")
          } else if (fval != "*") {
            nfp = split(fval, fparts, ",")
            for (fj = 1; fj <= nfp; fj++) {
              fp = fparts[fj]
              sub(/^~/, "", fp)
              if (fp !~ /^([0-9]+(-[0-9]*)?|-[0-9]+|\*)$/) {
                err(fname, "некорректный порт или диапазон «" fparts[fj] "» в " tok)
                break
              }
            }
          }
          continue
        }
        if (tok ~ /^--filter-(l7|icmp|ipp)/) { pfilter = 1; continue }
        if (tok ~ /^--(hostlist|hostlist-domains|hostlist-exclude|hostlist-exclude-domains|ipset|ipset-ip|ipset-exclude|ipset-exclude-ip)=/) { ptarget = 1; continue }
        if (tok ~ /^--lua-desync=/) {
          inst = substr(tok, 14)
          fn = inst; sub(/:.*/, "", fn)
          pdesync++
          hasblob = 0
          step_pos = ""
          step_seqovl = ""
          step_badsum = 0
          step_badseq = 0
          nk = split(inst, kv, ":")
          for (j = 2; j <= nk; j++) {
            key = kv[j]; sub(/=.*/, "", key)
            val = kv[j]; if (val ~ /=/) sub(/^[^=]*=/, "", val)
            if (key == "pos") step_pos = val
            if (key == "seqovl") step_seqovl = val
            if (key == "badsum") step_badsum = 1
            if (key == "badseq") step_badseq = 1
            if (key == "fool") {
              if (!(val in funcs)) err(fn, "fool=" val ": такой lua-функции нет — fool это имя функции маскировки, а не вид маскировки")
            } else if (key == "blob") {
              hasblob = 1
              blobval = val
              # tls_client_hello_clone builds the blob itself at run time, so a
              # blob it produced earlier in the profile needs no declaration
              if (fn != "tls_client_hello_clone" && !(val in blobs) && !(val in builtin_blob) && !(val in dyn_blob) && val !~ /^0x/ && val !~ /^%/)
                err(fn, "блоб «" val "» не объявлен: добавьте --blob=" val ":@файл")
            } else if (key == "strategy") {
              pstrats++
              if (val ~ /^[0-9]+$/) seen[val + 0] = 1
              if (fn == "circular" || fn == "learn") porch = 1
              continue
            }
            if (nused > 0 && !(key in used) && !(key in known))
              warn(fn, "параметр «" key "» не читает ни одна из подключённых lua-функций — проверьте имя")
          }
          if (fn == "tls_client_hello_clone" && hasblob) dyn_blob[blobval] = 1
          if (fn == "fake" && !hasblob) err(fn, "fake без blob: шаг завершается ошибкой на каждом пакете и пакет уходит без изменений")
          if (fn == "multidisorder" && step_seqovl != "") {
            if (step_pos ~ /^1(,|$)/ && step_seqovl ~ /^[0-9]+$/ && (step_seqovl + 0) >= 1)
              warn(fn, "seqovl=" step_seqovl " при первом pos=1: в multidisorder оверлап обязан быть меньше первого сплита (< pos[1]), движок отменит наложение")
          }
          if (fn == "fakeddisorder") {
            if (step_pos == "1")
              err(fn, "pos=1 в fakeddisorder: деление на позиции 0 запрещено ядром zapret2 (cannot split), шаг будет пропущен")
            else if (step_pos ~ /,/)
              warn(fn, "pos=" step_pos " в fakeddisorder: функция ожидает одиночный маркер позиции, а не список через запятую")
          }
          if (fn == "multisplit" && (step_badsum || step_badseq))
            warn(fn, "badsum/badseq на multisplit ломает оригинальные данные TCP: используйте fakedsplit или fake")
          if (nfuncs > 0 && !(fn in funcs)) err(fn, "нет lua-функции «" fn "» среди подключённых через --lua-init")
        }
        if (tok ~ /^--lua-desync=(circular|learn)/) porch = 1
      }
      flush()
      for (fi = 1; fi < pidx; fi++) {
        if (pnofilter[fi])
          warn("профиль " fi, "стоит не последним и не имеет фильтров (--filter-*/hostlist/ipset) — делает следующие профили недостижимыми")
      }
      if (errors > 0) exit 1
    }' "$d/catalog"
  lint_rc=$?
  rm -rf "$d"
  trap - EXIT INT TERM
  return "$lint_rc"
}

cmd_lint() {
  local out
  local rc
  out=$(lint_config "${1:-$CONFFILE}")
  rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  [ "$rc" -eq 0 ]
}

# Scan mangle tables on IPv4/IPv6 for third-party NFQUEUE jumps/queues that
# intercept traffic before nfqws2 or collide on NFQUEUE_NUM (-EBUSY).
check_nfq_rivals() {
  local c ours moddir found="" lines line fam ch q mod mprop mname md sfiles lvl tmp_s
  ours=" $IPT_GROUP_POST $IPT_GROUP_PRE $IPT_GROUP_FWD $IPT_GROUP_QOUT $IPT_GROUP_QIN $BENCH_CHAIN_OUT $BENCH_CHAIN_IN "
  moddir="${NFQWS_MODULES_DIR:-/data/adb/modules}"
  tmp_s="${TMPDIR:-/tmp}/nfqws_rivals.$$"
  for c in iptables ip6tables; do
    if [ "$c" = "ip6tables" ] && ! command -v ip6tables >/dev/null 2>&1; then
      continue
    fi
    fam="IPv4"
    [ "$c" = "ip6tables" ] && fam="IPv6"
    if ! "$c" -w -t mangle -S > "$tmp_s" 2>/dev/null; then
      rm -f "$tmp_s"
      continue
    fi
    lines=$(awk -v ours="$ours" '
      /^-A / && /-j NFQUEUE([[:space:]]|$)/ {
        ch = $2
        if (index(ours, " " ch " ") > 0) next
        q = "?"
        if (match($0, /--queue-num [0-9]+/)) {
          q = substr($0, RSTART + 12, RLENGTH - 12)
        } else if (match($0, /--queue-balance [0-9]+:[0-9]+/)) {
          q = substr($0, RSTART + 16, RLENGTH - 16)
        }
        key = ch "|" q
        if (!seen[key]++) print key
      }' "$tmp_s" 2>/dev/null)
    rm -f "$tmp_s"
    [ -n "$lines" ] || continue
    while IFS='|' read -r ch q; do
      [ -n "$ch" ] || continue
      mod=""
      if [ -d "$moddir" ]; then
        for md in "$moddir"/*; do
          [ -d "$md" ] || continue
          if [ "$md" = "$MODDIR" ]; then continue; fi
          case "${md##*/}" in nfqws2-android|"${MODDIR##*/}") continue ;; esac
          for sfiles in "$md"/*.sh "$md"/lib/*.sh "$md"/bin/*; do
            [ -f "$sfiles" ] || continue
            if [ "$q" != "?" ] && grep -qlE -- "queue-(num|balance)(=|[[:space:]]+)$q([^0-9:]|$)" "$sfiles" 2>/dev/null; then
              mprop="$md/module.prop"
              mname=""
              [ -f "$mprop" ] && mname=$(sed -n 's/^name=//p' "$mprop" | head -n 1 | tr -d '\r')
              mod="${mname:-${md##*/}}"
              break 2
            fi
            case "$ch" in
              PREROUTING|POSTROUTING|INPUT|OUTPUT|FORWARD) ;;
              *)
                if grep -qlF -- "$ch" "$sfiles" 2>/dev/null; then
                  mprop="$md/module.prop"
                  mname=""
                  [ -f "$mprop" ] && mname=$(sed -n 's/^name=//p' "$mprop" | head -n 1 | tr -d '\r')
                  mod="${mname:-${md##*/}}"
                  break 2
                fi ;;
            esac
          done
        done
      fi
      lvl="warn"
      [ "$q" = "$NFQUEUE_NUM" ] && lvl="fail"
      if [ -n "$mod" ]; then
        row "$lvl" nfq_rival "$(M "конфликт $fam NFQUEUE в mangle $ch (очередь $q, модуль «$mod») — возможен перехват пакетов" "conflicting $fam NFQUEUE in mangle $ch (queue $q, module \"$mod\") — packets may be intercepted")"
      else
        row "$lvl" nfq_rival "$(M "конфликт $fam NFQUEUE в mangle $ch (очередь $q) — стороннее правило перехватывает пакеты" "conflicting $fam NFQUEUE in mangle $ch (queue $q) — third-party rule may intercept packets")"
      fi
      found=1
    done <<EOF
$lines
EOF
  done
  rm -f "$tmp_s"
  if [ -z "$found" ]; then
    row ok nfq_rival "$(M 'конфликтующих NFQUEUE-правил не обнаружено' 'no conflicting NFQUEUE rules found')"
  fi
}

cmd_doctor() {
  row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
  fmt_kb() {
    local k="$1"
    if [ "$k" -ge 1024 ] 2>/dev/null; then
      printf '%d.%d MB' "$((k / 1024))" "$(( (k % 1024) * 10 / 1024 ))"
    else
      printf '%d KB' "$k"
    fi
  }
  local arch
  if [ "$(id -u)" = "0" ]; then
    row ok root "uid 0"
  else
    row fail root "$(M 'нужен root' 'root required')"
  fi
  arch=$(getprop ro.product.cpu.abi 2>/dev/null)
  row ok abi "$arch, $(M ядро kernel) $(uname -r)"
  if [ -x "$NFQWS_BIN" ]; then
    row ok nfqws2 "$(ls -l "$NFQWS_BIN" | awk '{print $5}') bytes"
  else
    row fail nfqws2 "$(M 'бинарник не найден или не исполняемый' 'binary is missing or not executable')"
  fi
  if [ -x "$NFQWS_BIN" ]; then
    local _dry_err
    if _dry_err=$(validate_conf_file "$CONFFILE" 2>&1); then
      row ok dry_run "$(M 'параметры nfqws2 валидны (--dry-run)' 'nfqws2 parameters valid (--dry-run)')"
    else
      row fail dry_run "$(M "ошибка параметров: $_dry_err" "parameter error: $_dry_err")"
    fi
  fi
  if command -v iptables >/dev/null 2>&1; then
    row ok iptables "$(M есть present)"
  else
    row fail iptables "$(M 'не найден' 'not found')"
  fi
  if command -v ip6tables >/dev/null 2>&1; then
    row ok ip6tables "$(M есть present)"
  else
    row warn ip6tables "$(M 'нет — отключите обработку IPv6' 'missing — turn IPv6 processing off')"
  fi
  has_ipt_feature iptables -p tcp --dport 65000 -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass \
    && row ok NFQUEUE "$(M 'цель NFQUEUE доступна' 'NFQUEUE target available')" \
    || row fail NFQUEUE "$(M 'ядро без NFQUEUE — модуль работать НЕ БУДЕТ' 'kernel has no NFQUEUE — the module will NOT work')"
  has_ipt_feature iptables -p tcp -m multiport --dports 80,443 -j RETURN \
    && row ok multiport "$(M есть present)" \
    || row warn multiport "$(M 'нет xt_multiport — правила ставятся по одному порту' 'no xt_multiport — rules are added per port')"
  local lim
  lim=$(detect_limiter iptables)
  case "$lim" in
    connbytes)   row ok limiter "$(M "есть connbytes: лимит исх. $PKT_LIMIT_OUT / вх. $PKT_LIMIT_IN пак. на соединение" "connbytes present: limit out $PKT_LIMIT_OUT / in $PKT_LIMIT_IN packets per connection")" ;;
    connmark_out) row warn limiter "$(M "нет connbytes: лимит вх./исх. $PKT_LIMIT_IN/$PKT_LIMIT_OUT пак. на соединение через CONNMARK" "no connbytes: in/out limit $PKT_LIMIT_IN/$PKT_LIMIT_OUT packets per connection via CONNMARK")" ;;
  esac
  row ok quota "$(M "квоты пакетов: исх. $PKT_LIMIT_OUT / вх. $PKT_LIMIT_IN ($lim)" "packet quotas: out $PKT_LIMIT_OUT / in $PKT_LIMIT_IN ($lim)")"

  # the classes of mistake --dry-run cannot see (it never starts Lua)
  local lint_out
  local lrc
  local lerr
  local lwarn
  lint_out=$(lint_config "$CONFFILE" 2>/dev/null); lrc=$?
  lerr=$(printf '%s\n' "$lint_out" | grep -c '^error' 2>/dev/null || true)
  lwarn=$(printf '%s\n' "$lint_out" | grep -c '^warn' 2>/dev/null || true)
  if [ "${lerr:-0}" -gt 0 ]; then
    row fail lint "$(M "конфиг: $lerr ошибок, $lwarn предупреждений — nfqws2-ctl lint" "config: $lerr errors, $lwarn warnings — nfqws2-ctl lint")"
  elif [ "${lwarn:-0}" -gt 0 ]; then
    row warn lint "$(M "конфиг: $lwarn предупреждений — nfqws2-ctl lint" "config: $lwarn warnings — nfqws2-ctl lint")"
  elif [ "$lrc" -ne 0 ]; then
    row fail lint "$(M 'конфиг не читается' 'config cannot be read')"
  else
    row ok lint "$(M 'конфиг без замечаний' 'config has no findings')"
  fi

  # same idea for the lists: entries the engine would ignore or read differently
  local ll_out
  local llerr
  local llwarn
  ll_out=$(lint_lists 2>/dev/null)
  llerr=$(printf '%s' "$ll_out" | grep -c '^error' 2>/dev/null || true)
  llwarn=$(printf '%s' "$ll_out" | grep -c '^warn' 2>/dev/null || true)
  if [ "${llerr:-0}" -gt 0 ]; then
    row fail lists "$(M "списки: $llerr ошибок, $llwarn предупреждений — nfqws2-ctl lint-lists" "lists: $llerr errors, $llwarn warnings — nfqws2-ctl lint-lists")"
  elif [ "${llwarn:-0}" -gt 0 ]; then
    row warn lists "$(M "списки: $llwarn предупреждений — nfqws2-ctl lint-lists" "lists: $llwarn warnings — nfqws2-ctl lint-lists")"
  else
    row ok lists "$(M 'списки без замечаний' 'lists have no findings')"
  fi

  # Clean up orphaned benchmark chains and processes killed via SIGKILL
  if bench_leftovers; then
    local bpid=""
    [ -f "$STATE_DIR/probe.pid" ] && bpid=$(head -n 1 "$STATE_DIR/probe.pid" 2>/dev/null | tr -d '\r')
    case "$bpid" in ''|0|*[!0-9]*) bpid="" ;; esac
    if [ -n "$bpid" ] && [ -r "/proc/$bpid/cmdline" ]; then
      case "$(tr '\0' ' ' < "/proc/$bpid/cmdline" 2>/dev/null)" in
        *nfqws2-ctl*|*sh*|*bash*|*dash*) ;;
        *) bpid="" ;;
      esac
    fi
    if [ -n "$bpid" ] && kill -0 "$bpid" 2>/dev/null; then
      row info bench "$(M 'подбор стратегий идёт сейчас' 'strategy bench is running now')"
    else
      row warn bench "$(M 'подбор оставил свои цепи или экземпляры — остановка службы их снимет' 'the bench left its chains or instances behind — stopping the service removes them')"
    fi
  else
    row ok bench "$(M 'хвостов подбора нет' 'no bench leftovers')"
  fi
  local tp_disp="${TCP_PORTS=80,443}"
  local up_disp="${UDP_PORTS=443}"
  [ -z "${TCP_PORTS+x}" ] && tp_disp="80,443" || tp_disp="$TCP_PORTS"
  [ -z "${UDP_PORTS+x}" ] && up_disp="443" || up_disp="$UDP_PORTS"
  if [ "${AUTO_PORTS:-0}" = "1" ] || [ "$TCP_PORTS" = "auto" ]; then
    tp_disp=$(collect_capture_ports tcp 2>/dev/null)
    [ -n "$tp_disp" ] || tp_disp="80,443"
    tp_disp="$tp_disp (auto)"
  fi
  if [ "${AUTO_PORTS:-0}" = "1" ] || [ "$UDP_PORTS" = "auto" ]; then
    up_disp=$(collect_capture_ports udp 2>/dev/null)
    [ -n "$up_disp" ] || up_disp="none"
    up_disp="$up_disp (auto)"
  fi
  row ok auto_ports "$(M "активные порты: TCP: $tp_disp | UDP: $up_disp" "active ports: TCP: $tp_disp | UDP: $up_disp")"
  if [ "$NAT_FIX" = "1" ]; then
    local nat_hits
    nat_hits=$(iptables -w -t nat -L "$IPT_GROUP_NAT" -n -v -x 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $3 == "MASQUERADE" { n++; total += $1 } END { if (n) printf "%.0f", total }')
    if [ -n "$nat_hits" ]; then
      row info nat_fix "$(M "правило NAT fix на месте; пакетов прошло: $nat_hits" "NAT fix rule in place; packets matched: $nat_hits")"
    else
      row info nat_fix "$(M 'правило NAT fix не найдено (служба остановлена?)' 'NAT fix rule not found (service stopped?)')"
    fi
  fi
  if [ "$IPV6_ENABLED" = "1" ]; then
    if _firewall_family_ok ip6tables; then
      row ok ipv6_rules "$(M 'правила IPv6 установлены' 'IPv6 rules installed')"
    else
      row fail ipv6_rules "$(M 'правила IPv6 не установлены — IPv6 не перехватывается' 'IPv6 rules missing — IPv6 traffic is not intercepted')"
    fi
  fi
  if ! has_ipt_feature iptables -m owner --uid-owner 0 -j RETURN; then
    row warn owner "$(M 'нет xt_owner — фильтр приложений не сработает' 'no xt_owner — app filter will not work')"
  elif ! owner_postrouting_ok iptables; then
    row fail owner "$(M 'баг xt_owner в mangle POSTROUTING (ядро 3.18?) — фильтр приложений опасен и отключён' 'xt_owner bug in mangle POSTROUTING (kernel 3.18?) — app filter is unsafe and disabled')"
  else
    row ok owner "$(M 'фильтр приложений доступен' 'app filter available')"
  fi
  if app_mode_active; then
    local n=$(app_uid_count)
    if [ "$n" = "0" ]; then
      row warn apps "$(M "режим $APP_MODE, но apps.list не разрешился в UID ($(list_count "$CONFDIR/apps.list") пакетов)" "mode $APP_MODE, but apps.list resolved to no UID ($(list_count "$CONFDIR/apps.list") packages)")"
    else
      row ok apps "$(M "режим $APP_MODE, $n UID" "mode $APP_MODE, $n UID")"
    fi
  else
    row info apps "$(M 'фильтр по приложениям выключен' 'app filter is off')"
  fi
  local stealth_cap
  local sbin
  local dhandler
  stealth_cap=$(detect_stealth_capabilities 2>/dev/null)
  case "$stealth_cap" in
    susfs:*)
      sbin="${stealth_cap#susfs:}"
      row ok stealth "$(M "SuSFS активен ($sbin)" "SuSFS active ($sbin)")"
      ;;
    ksud_umount)
      row ok stealth "$(M "KernelSU umount активен (/data/adb/ksud)" "KernelSU umount active (/data/adb/ksud)")"
      ;;
    denylist:*)
      dhandler="${stealth_cap#denylist:}"
      row ok stealth "$(M "Denylist обработчик: $dhandler" "Denylist handler: $dhandler")"
      ;;
    *)
      row info stealth "$(M "базовый режим (без SuSFS / ksud umount)" "standard mode (no SuSFS / ksud umount)")"
      ;;
  esac
  if [ -e /proc/sys/net/netfilter/nf_conntrack_checksum ]; then
    local est
    local cnt
    local mx
    est=$(sysctl -n net.netfilter.nf_conntrack_tcp_timeout_established 2>/dev/null)
    cnt=$(sysctl -n net.netfilter.nf_conntrack_count 2>/dev/null)
    mx=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null)
    row ok conntrack "timeout_established=${est:-?}$(M с s), $(M записей entries) ${cnt:-?}/${mx:-?}"
  else
    row warn conntrack "$(M 'нет nf_conntrack sysctl' 'no nf_conntrack sysctl')"
  fi
  local ts_val=""
  local ts_node="${PROC_SYS_ROOT:-/proc/sys}/net/ipv4/tcp_timestamps"
  if [ -r "$ts_node" ]; then
    ts_val=$(tr -d ' \t\r\n' < "$ts_node" 2>/dev/null)
  elif command -v sysctl >/dev/null 2>&1; then
    ts_val=$(sysctl -n net.ipv4.tcp_timestamps 2>/dev/null | tr -d ' \t\r\n')
  fi
  case "$ts_val" in
    1) row ok tcp_ts "$(M 'net.ipv4.tcp_timestamps = 1 (TCP TS активен)' 'net.ipv4.tcp_timestamps = 1 (TCP TS active)')" ;;
    0) row warn tcp_ts "$(M 'net.ipv4.tcp_timestamps = 0 — стратегии с tcp_ts будут полагаться на фолбэк или не сработают' 'net.ipv4.tcp_timestamps = 0 — tcp_ts strategies require fallback or may fail')" ;;
  esac
  if vpn_active; then
    row warn vpn "$(M 'активен VPN-интерфейс — трафик может уходить мимо nfqws2' 'active VPN interface — traffic may bypass nfqws2')"
  else
    row ok vpn "$(M 'сторонних VPN-интерфейсов нет' 'no third-party VPN interfaces')"
  fi
  local priv_dns
  priv_dns=$(settings get global private_dns_mode 2>/dev/null)
  case "$priv_dns" in
    hostname|opportunistic)
      row info ech "$(M 'Private DNS активен; для отключения ECH в Chrome: chrome://flags/#encrypted-client-hello' 'Private DNS active; to disable ECH in Chrome: chrome://flags/#encrypted-client-hello')"
      ;;
    *)
      row ok ech "$(M 'Private DNS: выкл/стандарт; при блокировках Cloudflare отключите ECH в браузере' 'Private DNS: off/standard; if Cloudflare blocked, disable ECH in browser')"
      ;;
  esac
  if [ "$ENABLE_HOTSPOT" = "1" ]; then
    if command -v settings >/dev/null 2>&1; then
      local to_val
      local bpf_val=""
      to_val=$(settings get global tether_offload_disabled 2>/dev/null)
      if command -v device_config >/dev/null 2>&1; then
        bpf_val=$(device_config get tethering override_bpf_offload 2>/dev/null)
      fi
      if [ "$to_val" = "1" ]; then
        if [ "$bpf_val" = "false" ]; then
          row ok hotspot "$(M 'точка доступа: аппаратный и BPF оффлоад отключены' 'hotspot: hardware & BPF offload disabled')"
        else
          row ok hotspot "$(M 'точка доступа: аппаратный оффлоад отключен' 'hotspot: hardware offload disabled')"
        fi
      else
        row warn hotspot "$(M 'точка доступа: оффлоад включен' 'hotspot: hardware offload enabled')"
      fi
    else
      row info hotspot "$(M 'обход для точки доступа включен' 'hotspot bypass enabled')"
    fi
    row info hotspot_ts "$(M 'раздача Windows: автофолбэк при отсутствии TCP TS активен (или включите в Windows: netsh interface tcp set global timestamps=enabled)' 'Windows hotspot: automatic non-TS fallback active (or run: netsh interface tcp set global timestamps=enabled)')"
  else
    row info hotspot "$(M 'обход для точки доступа выключен' 'hotspot bypass disabled')"
  fi
  if is_running; then
    local _pid
    local _cg
    local _rss
    local _hwm
    local _ram_text
    _pid=$(cat "$PIDFILE" 2>/dev/null | tr -d '\r')
    case "$_pid" in ''|0|*[!0-9]*) _pid="" ;; esac
    row ok process "nfqws2 PID ${_pid:-?}"
    if [ -n "$_pid" ] && [ -d "/proc/$_pid" ]; then
      _rss=$(awk '/^VmRSS:/ { print $2 }' "/proc/$_pid/status" 2>/dev/null)
      _hwm=$(awk '/^VmHWM:/ { print $2 }' "/proc/$_pid/status" 2>/dev/null)
      if [ -z "$_rss" ] && [ -r "/proc/$_pid/statm" ]; then
        local _res_pages
        _res_pages=$(awk '{ print $2 }' "/proc/$_pid/statm" 2>/dev/null)
        [ -n "$_res_pages" ] && _rss=$(( _res_pages * 4 ))
      fi
      if [ -n "$_rss" ] && [ "$_rss" -ge 0 ] 2>/dev/null; then
        _ram_text="$(fmt_kb "$_rss") (VmRSS: ${_rss} KB)"
        if [ -n "$_hwm" ] && [ "$_hwm" -gt "$_rss" ] 2>/dev/null; then
          _ram_text="$_ram_text, peak $(fmt_kb "$_hwm")"
        fi
        row ok RAM "$_ram_text"
      else
        row info RAM "$(M 'не удалось определить' 'could not determine')"
      fi
    else
      row info RAM "$(M 'процесс недоступен в /proc' 'process unavailable in /proc')"
    fi
    _cg=""
    [ -n "$_pid" ] && [ -r "/proc/$_pid/cgroup" ] && _cg=$(tr '\n' ' ' < "/proc/$_pid/cgroup" 2>/dev/null)
    row info cgroup "${_cg:-$(M недоступно unavailable)}"
  elif [ "$(cat "$HOME_PAUSED_FILE" 2>/dev/null)" = "@vpn" ]; then
    row info process "$(M "пауза: активен VPN" "paused: VPN active")"
    row info RAM "$(M 'пауза' 'paused')"
  elif [ "$(cat "$HOME_PAUSED_FILE" 2>/dev/null)" = "@wl" ]; then
    row info process "$(M 'пауза: у оператора белые списки' 'paused: the operator turned on white lists')"
    row info RAM "$(M 'пауза' 'paused')"
  elif [ -f "$HOME_PAUSED_FILE" ]; then
    row info process "$(M "пауза: домашняя Wi-Fi «$(cat "$HOME_PAUSED_FILE")»" "paused: home Wi-Fi “$(cat "$HOME_PAUSED_FILE")”")"
    row info RAM "$(M 'пауза' 'paused')"
  else
    row info process "$(M 'не запущен' 'not running')"
    row info RAM "$(M 'не запущен' 'not running')"
  fi
  if grep -q "nfqws2-android" "${SYS_POWER_ROOT:-/sys/power}/wake_lock" 2>/dev/null; then
    row ok wakelock "$(M удерживается held)"
  elif [ "$WAKELOCK" = "1" ]; then
    row warn wakelock "$(M 'включён в настройках, но не удерживается' 'enabled in settings, but not held')"
  else
    row info wakelock "$(M выключен off)"
  fi
  if [ -f "$WN_PIDFILE" ] && kill -0 "$(cat "$WN_PIDFILE" 2>/dev/null)" 2>/dev/null; then
    row ok netwatch "$(M 'работает: мгновенная реакция на смену сети' 'running: instant reaction to network changes')"
  elif [ "$WATCHDOG" != "1" ] && [ "$HOME_WIFI" != "1" ] && [ "$NET_STRATEGY" != "1" ] && [ "$VPN_PAUSE" != "1" ]; then
    row info netwatch "$(M 'выключен вместе с контролем работы' 'off together with the watchdog')"
  elif has_ip; then
    row warn netwatch "$(M 'не запущен — правила обновятся только по watchdog (раз в 20 сек)' 'not running — rules are refreshed by the watchdog only (every 20 s)')"
  else
    row info netwatch "$(M 'команда ip недоступна — работает только опрос watchdog' 'ip command unavailable — watchdog polling only')"
  fi
  if is_running; then
    local qn
    qn=$(cat "${PROC_NET_ROOT:-/proc/net}/netfilter/nfnetlink_queue" 2>/dev/null | awk -v q="$NFQUEUE_NUM" '$1 == q { print }')
    if [ -n "$qn" ]; then
      set -- $qn
      local q_drop="${6:-0}"
      local q_err="${7:-0}"
      case "$q_drop" in ''|*[!0-9]*) q_drop=0 ;; esac
      case "$q_err" in ''|*[!0-9]*) q_err=0 ;; esac
      if [ "$q_drop" -gt 0 ] || [ "$q_err" -gt 0 ]; then
        row fail queue "$(M "переполнение очереди: сброшено ядром $q_drop, ошибок доставки $q_err — nfqws2 не успевает" "queue overflow: $q_drop dropped by kernel, $q_err delivery errors — nfqws2 can't keep up")"
      else
        row ok queue "$(M 'работает, переполнений нет' 'working, no overflows')"
      fi
    else
      row fail queue "$(M "процесс запущен, но НЕ привязан к очереди $NFQUEUE_NUM" "process is running but NOT bound to queue $NFQUEUE_NUM")"
    fi
    # Count rules routing traffic into NFQUEUE rather than mere jump existence
    local nq
    nq=$(iptables -w -t mangle -S $IPT_GROUP_POST 2>/dev/null | grep -cE -- '-j (NFQUEUE|nfqws_qout)')
    if firewall_ok; then
      row ok rules "$(M "правила iptables на месте, в очередь ведут $nq" "iptables rules in place, $nq lead to the queue")"
    else
      row fail rules "$(M 'нет правил, отправляющих пакеты в очередь — nfqws2 их не увидит' 'no rules send packets to the queue — nfqws2 will see nothing')"
    fi
  fi
  check_nfq_rivals
  if [ "$LOG_LEVEL" = "1" ]; then row warn debug "$(M 'включён подробный журнал — обработка заметно медленнее' 'verbose log is on — processing is noticeably slower')"; fi
}
