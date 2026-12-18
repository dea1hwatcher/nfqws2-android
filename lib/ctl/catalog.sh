#!/system/bin/sh
# lib/ctl/catalog.sh — catalog
# Strategy catalog browsing, modular block application into active
# strategies/config, and restoration of overwritten preset archives.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

cmd_list_catalogs() {
  local cat
  local label
  local file
  local cnt
  for cat in tcp_tls tcp_http udp_quic udp_voice; do
    case "$cat" in
      tcp_tls) label="TCP TLS (HTTPS)" ;;
      tcp_http) label="HTTP 80" ;;
      udp_quic) label="UDP QUIC (HTTP/3)" ;;
      udp_voice) label="Voice (Discord/STUN)" ;;
    esac
    file=$(catalog_file "$cat" 2>/dev/null)
    cnt=0
    if [ -n "$file" ] && [ -f "$file" ]; then
      cnt=$(grep -cvE '^[[:space:]]*(#|$)' "$file" 2>/dev/null || :)
      [ -n "$cnt" ] || cnt=0
    fi
    printf '%s\t%s\t%s\n' "$cat" "$label" "$cnt"
  done
}

cmd_get_catalog() {
  local cat="$1"
  local file
  local idx=0
  local line
  file=$(catalog_file "$cat" 2>/dev/null)
  if [ -z "$file" ] || [ ! -f "$file" ]; then
    echo "Каталог '$cat' не найден" >&2
    return 1
  fi
  while IFS= read -r line; do
    case "$line" in
      ''|\#*) continue ;;
    esac
    idx=$((idx + 1))
    printf '%d\t%s\n' "$idx" "$line"
  done < "$file"
}

_cat_replace_payload_block() { # <payload_name> <desync_line> <src_conf> <out_conf>
  NFQWS_CAT_PAYLOAD="$1" NFQWS_CAT_LINE="$2" awk '
    function remap_line(s, rank,   out_s, num_s, num_n, pref, rest) {
      if (s ~ /^[[:space:]]*#/) return s
      out_s = ""
      while (match(s, /:strategy=[0-9]+/)) {
        pref = substr(s, 1, RSTART + 9)
        rest = substr(s, RSTART + RLENGTH)
        num_s = substr(s, RSTART + 10, RLENGTH - 10)
        num_n = num_s + 0
        if (num_n in rank) num_s = rank[num_n]
        out_s = out_s pref num_s
        s = rest
      }
      return out_s s
    }
    function flush_prof(   k, line, out, on, in_blk, skip_dup, replaced, seen, max_s, v, cnt, rank, need_remap, s, num_n) {
      if (pn == 0) return
      on = 0; in_blk = 0; skip_dup = 0; replaced = 0
      for (k = 1; k <= pn; k++) {
        line = pbuf[k]
        if (in_blk) {
          if (line ~ /^[[:space:]]*(--payload=|--(in|out)-range=|--new([[:space:]]|$|"))/ || line ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
            if (!skip_dup) out[++on] = "            " desync
            in_blk = 0; skip_dup = 0
          } else if (line ~ /"/) {
            if (!skip_dup) {
              out[++on] = "            " desync "\""
            } else if (on > 0) {
              sub(/[[:space:]]*$/, "", out[on])
              out[on] = out[on] "\""
            } else {
              out[++on] = "            \""
            }
            in_blk = 0; skip_dup = 0
            continue
          } else {
            continue
          }
        }
        if (line ~ pat) {
          if (replaced) {
            if (line ~ /"[[:space:]]*$/) {
              if (on > 0) {
                sub(/[[:space:]]*$/, "", out[on])
                out[on] = out[on] "\""
              } else {
                out[++on] = "            \""
              }
            } else {
              in_blk = 1; skip_dup = 1
            }
            continue
          }
          replaced = 1
          if (line ~ /"[[:space:]]*$/) {
            sub(/"[[:space:]]*$/, "", line)
            out[++on] = line
            out[++on] = "            " desync "\""
          } else {
            out[++on] = line
            in_blk = 1; skip_dup = 0
          }
          continue
        }
        out[++on] = line
      }
      if (in_blk && !skip_dup) out[++on] = "            " desync

      # Keep circular :strategy=1..N numbers contiguous after removing strategies in a replaced block.
      if (replaced && on > 0) {
        split("", seen); split("", rank); max_s = 0
        for (k = 1; k <= on; k++) {
          if (out[k] ~ /^[[:space:]]*#/) continue
          s = out[k]
          while (match(s, /:strategy=[0-9]+/)) {
            num_n = substr(s, RSTART + 10, RLENGTH - 10) + 0
            seen[num_n] = 1
            if (num_n > max_s) max_s = num_n
            s = substr(s, RSTART + RLENGTH)
          }
        }
        if (max_s > 0) {
          cnt = 0; need_remap = 0
          for (v = 1; v <= max_s; v++) {
            if (v in seen) {
              cnt++
              rank[v] = cnt
              if (v != cnt) need_remap = 1
            }
          }
          if (need_remap) {
            for (k = 1; k <= on; k++) out[k] = remap_line(out[k], rank)
          }
        }
      }
      for (k = 1; k <= on; k++) print out[k]
      pn = 0
    }
    BEGIN {
      p = ENVIRON["NFQWS_CAT_PAYLOAD"]
      desync = ENVIRON["NFQWS_CAT_LINE"]
      pn = 0
      pat = "--payload=" p "([[:space:]]|,|$|\")"
    }
    /^[[:space:]]*--new([[:space:]]|$|")/ || /^[A-Za-z_][A-Za-z0-9_]*=/ {
      flush_prof()
    }
    { pbuf[++pn] = $0 }
    END { flush_prof() }
  ' "$3" > "$4"
}

_cat_resolve_blob_file() { # <token> -> prints resolved filename under $BLOBS_DIR or returns 1
  local tok="$1" cand=""
  case "$tok" in
    tls_google|tls_clienthello_www_google_com) cand="tls_clienthello.bin" ;;
    tls_google2) cand="tls_clienthello_www_google_com_2.bin" ;;
    tls_google3) cand="tls_clienthello_www_google_com_3.bin" ;;
    quic_google|quic_initial_www_google_com) cand="quic_initial.bin" ;;
    quic_google2) cand="quic_initial_www_google_com_2.bin" ;;
    quic_google3) cand="quic_initial_www_google_com_3.bin" ;;
    quic_rutube) cand="quic_initial_rutube_ru.bin" ;;
    tls_max|tls_max_ru) cand="tls_clienthello_max_ru.bin" ;;
    tls_web_max|web_max_ru) cand="tls_clienthello_web_max_ru.bin" ;;
    tls_alfabank) cand="tls_clienthello_alfabank_ru.bin" ;;
    tls_hcaptcha) cand="tls_clienthello_hcaptcha_com.bin" ;;
    tls_deepseek) cand="tls_clienthello_chat_deepseek_com.bin" ;;
    http_ovh|ovhcloud) cand="fake_http_ovhcloud.bin" ;;
    http_iana) cand="http_iana_org.bin" ;;
    tls_sferum) cand="tls_clienthello_www_sferum_ru.bin" ;;
    tls_4pda) cand="tls_clienthello_4pda_to.bin" ;;
    tls_sochi) cand="tls_clienthello_sochi_park.bin" ;;
    tls_vk) cand="tls_clienthello_vk_com.bin" ;;
    quic_vk) cand="quic_initial_vk_com.bin" ;;
    quic_4pda) cand="quic_initial_4pda_to.bin" ;;
    stun2) cand="stun2.bin" ;;
    zero256) cand="zero_256.bin" ;;
    zero64|fake_zero64) cand="legacy_zero64.bin" ;;
    discord_active|ACTIVE_DISCORD_UDP|discord_udp) cand="quic_initial_steamcommunity_com.bin" ;;
    fake_tls|tls2n) cand="tls_clienthello.bin" ;;
    tls_clienthello_www_onetrust_com) cand="tls_clienthello_max_ru.bin" ;;
    *)
      if [ -f "$BLOBS_DIR/$tok.bin" ]; then cand="$tok.bin"
      elif [ -f "$BLOBS_DIR/$tok" ]; then cand="$tok"
      else cand="$tok.bin"
      fi ;;
  esac
  [ -f "$BLOBS_DIR/$cand" ] || heal_blob "$BLOBS_DIR/$cand" >/dev/null 2>&1 || return 1
  printf '%s\n' "$cand"
}

_cat_inject_base_flag() { # <conf_file> <flag> <anchor_regex>
  local target="$1" flag="$2" anchor="$3" tmp_inj="$STATE_DIR/cat_inj.$$.tmp"
  NFQWS_INJ_FLAG="$flag" NFQWS_INJ_ANCHOR="$anchor" awk '
    function qcount(s,   t) { t = s; return gsub(/"/, "", t) }
    BEGIN { flag = ENVIRON["NFQWS_INJ_FLAG"]; anchor = ENVIRON["NFQWS_INJ_ANCHOR"] }
    {
      lines[NR] = $0
      if ($0 ~ /^NFQWS_BASE_ARGS=/) {
        b_start = NR; in_b = 1
        if (anchor != "" && $0 ~ anchor) last = NR
        if (qcount($0) % 2 == 0) { b_end = NR; in_b = 0 }
        next
      }
      if (in_b) {
        if (anchor != "" && $0 ~ anchor) last = NR
        if (qcount($0) % 2 == 1) { b_end = NR; in_b = 0 }
      }
    }
    END {
      ins = (anchor != "" && last) ? last : (b_end ? b_end : b_start)
      for (i = 1; i <= NR; i++) {
        if (ins && i == ins) {
          if (lines[i] ~ /"[[:space:]]*$/) {
            sub(/"[[:space:]]*$/, "", lines[i])
            print lines[i]
            print "                 " flag "\""
          } else {
            print lines[i]
            print "                 " flag
          }
        } else {
          print lines[i]
        }
      }
    }' "$target" > "$tmp_inj" && [ -s "$tmp_inj" ] && mv -f "$tmp_inj" "$target"
  rm -f "$tmp_inj" 2>/dev/null
}

cmd_catalog_apply_module() {
  local cat="$1"
  local idx="$2"
  local file
  local line
  local cur_idx=0
  file=$(catalog_file "$cat" 2>/dev/null)
  if [ -z "$file" ] || [ ! -f "$file" ]; then
    echo "Каталог '$cat' не найден" >&2
    return 1
  fi
  case "$idx" in
    ''|*[!0-9]*) echo "Некорректный номер: $idx" >&2; return 1 ;;
  esac
  while IFS= read -r line; do
    case "$line" in ''|\#*) continue ;; esac
    cur_idx=$((cur_idx + 1))
    if [ "$cur_idx" -eq "$idx" ]; then
      break
    fi
  done < "$file"
  if [ "$cur_idx" -ne "$idx" ] || [ -z "$line" ]; then
    echo "Элемент #$idx не найден в каталоге $cat" >&2
    return 1
  fi

  if grep -qE '^SMART_CONF_VER=|--lua-desync=(\$SMART|smart):' "$CONFFILE" 2>/dev/null; then
    echo "Подмена модулей недоступна для Умного режима (smart): используйте переключение вариантов или стандартный пресет" >&2
    return 1
  fi

  local tmp="$STATE_DIR/cat_apply.$$.conf"

  case "$cat" in
    udp_quic)
      NFQWS_CAT_LINE="$line" awk '
        BEGIN { desync = ENVIRON["NFQWS_CAT_LINE"]; in_q = 0 }
        /^NFQWS_ARGS_QUIC="/ {
          print "NFQWS_ARGS_QUIC=\"--filter-udp=443 --filter-l7=quic"
          print "                 --payload=quic_initial"
          print "                 " desync "\""
          if ($0 ~ /"[[:space:]]*$/ && $0 !~ /^NFQWS_ARGS_QUIC="[[:space:]]*$/) { in_q = 0 }
          else { in_q = 1 }
          next
        }
        in_q {
          if ($0 ~ /"/) { in_q = 0 }
          next
        }
        { print }
      ' "$CONFFILE" > "$tmp"
      ;;
    udp_voice)
      NFQWS_CAT_LINE="$line" awk '
        BEGIN { desync = ENVIRON["NFQWS_CAT_LINE"]; in_u = 0 }
        /^NFQWS_ARGS_UDP="/ {
          print "NFQWS_ARGS_UDP=\"--filter-udp=590-600,1400,3478-3481,5349,19294-19344,49152-65535"
          print "                --filter-l7=wireguard,stun,discord,unknown"
          print "                --out-range=<n2"
          print "                --payload=wireguard_initiation,wireguard_response,wireguard_cookie,stun,discord_ip_discovery,unknown"
          print "                " desync "\""
          if ($0 ~ /"[[:space:]]*$/ && $0 !~ /^NFQWS_ARGS_UDP="[[:space:]]*$/) { in_u = 0 }
          else { in_u = 1 }
          next
        }
        in_u {
          if ($0 ~ /"/) { in_u = 0 }
          next
        }
        { print }
      ' "$CONFFILE" > "$tmp"
      ;;
    tcp_http) _cat_replace_payload_block "http_req" "$line" "$CONFFILE" "$tmp" ;;
    tcp_tls)  _cat_replace_payload_block "tls_client_hello" "$line" "$CONFFILE" "$tmp" ;;
  esac

  if cmp -s "$tmp" "$CONFFILE"; then
    rm -f "$tmp"
    echo "Модуль не применён: в конфиге нет блока для каталога $cat" >&2
    return 1
  fi

  local needed_mods="" fn mod
  for fn in $(printf '%s\n' "$line" | awk '{
    s = $0
    while (match(s, /(--lua-desync|ipfrag|hostkey)=[A-Za-z0-9_]+/)) {
      tok = substr(s, RSTART, RLENGTH)
      sub(/^.*=/, "", tok)
      print tok
      s = substr(s, RSTART + RLENGTH)
    }
  }' | sort -u); do
    for mod in zapret-antidpi.lua zapret-auto.lua z2k-circumvolve.lua z2k-quic-crypto.lua z2k-modern-core.lua zapret-multishake.lua zapret-custom.lua custom_funcs.lua; do
      if [ -f "$LUA_DIR/$mod" ] && grep -qE "^function[[:space:]]+${fn}\(" "$LUA_DIR/$mod"; then
        case " $needed_mods " in
          *" $mod "*) ;;
          *) needed_mods="${needed_mods:+$needed_mods }$mod" ;;
        esac
        break
      fi
    done
  done
  if [ -n "$needed_mods" ]; then
    for mod in $needed_mods; do
      grep -qF "/$mod" "$tmp" 2>/dev/null && continue
      _cat_inject_base_flag "$tmp" "--lua-init=@\$LUA_DIR/$mod" "--lua-init="
    done
  fi

  local bname bfile clone_blobs=""
  clone_blobs=$(printf '%s\n' "$line" | awk '{
    s = $0
    while (match(s, /tls_client_hello_clone:[^[:space:]]*blob=[A-Za-z0-9_.-]+/)) {
      tok = substr(s, RSTART, RLENGTH)
      sub(/^.*blob=/, "", tok)
      sub(/[:[:space:]].*$/, "", tok)
      print tok
      s = substr(s, RSTART + RLENGTH)
    }
  }')
  for bname in $(printf '%s\n' "$line" | awk '{
    s = $0
    while (match(s, /:(blob|fake_blob|seqovl_pattern|pattern|fallback)=[A-Za-z0-9_.-]+/)) {
      tok = substr(s, RSTART, RLENGTH)
      sub(/^.*=/, "", tok)
      print tok
      s = substr(s, RSTART + RLENGTH)
    }
  }' | sort -u); do
    case "$bname" in
      0x*|0X*|fake_default_tls|fake_default_http|fake_default_quic) continue ;;
    esac
    case " $(printf '%s' "$clone_blobs" | tr '\n' ' ') " in
      *" $bname "*) continue ;;
    esac
    grep -qE -- "--blob=${bname}:" "$tmp" 2>/dev/null && continue
    bfile=$(_cat_resolve_blob_file "$bname") || {
      rm -f "$tmp"
      echo "Ошибка: отсутствует бинарный файл блоба для '$bname'" >&2
      return 1
    }
    _cat_inject_base_flag "$tmp" "--blob=${bname}:@\$BLOBS_DIR/${bfile}" ""
  done

  local err
  if ! err=$(validate_conf_file "$tmp" 2>&1); then
    echo "Ошибка валидации при подмене модуля: $err" >&2
    rm -f "$tmp"
    return 1
  fi

  archive_replaced_preset "$CONFFILE"
  cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
  if ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$CONFFILE"; then
    rm -f "$tmp"; return 1
  fi
  echo "OK: модуль $cat (#$idx) успешно внедрён в действующий пресет"
  need_restart_note
}

cmd_list_replaced_strategies() {
  local rep_dir="$CONFDIR/strategies/replaced"
  local f
  local bname
  local dt
  local sz
  if [ ! -d "$rep_dir" ]; then
    return 0
  fi
  for f in "$rep_dir"/*.conf; do
    [ -f "$f" ] || continue
    bname="${f##*/}"
    sz=$(wc -c < "$f" 2>/dev/null || echo 0)
    dt=$(echo "$bname" | sed -n 's/.*[._]\([0-9]\{8\}_[0-9]\{6\}\)\.conf/\1/p')
    if [ -z "$dt" ]; then
      dt=$(date -r "$f" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "—")
    else
      dt=$(echo "$dt" | sed 's/^\([0-9]\{4\}\)\([0-9]\{2\}\)\([0-9]\{2\}\)_\([0-9]\{2\}\)\([0-9]\{2\}\)\([0-9]\{2\}\)/\1-\2-\3 \4:\5:\6/')
    fi
    printf '%s\t%s\t%s\n' "$bname" "$dt" "$sz"
  done | LC_ALL=C sort -r -t "$(printf '\t')" -k2
}

cmd_restore_replaced_strategy() {
  local name="$1"
  local f
  case "$name" in
    ''|*/*|*\\*|..*) echo "Некорректное имя файла" >&2; return 1 ;;
  esac
  case "$name" in
    *.conf) f="$CONFDIR/strategies/replaced/$name" ;;
    *) f="$CONFDIR/strategies/replaced/$name.conf" ;;
  esac
  if [ ! -f "$f" ]; then
    echo "Архивный пресет не найден: $name" >&2
    return 1
  fi
  local err
  if ! err=$(validate_conf_file "$f" 2>&1); then
    echo "Ошибка валидации архивного пресета: $err" >&2
    return 1
  fi
  archive_replaced_preset "$CONFFILE"
  cp -f "$CONFFILE" "$CONFFILE.bak" 2>/dev/null
  local tmp="$CONFFILE.restore.$$"
  if ! cp -f "$f" "$tmp" || ! chmod 0644 "$tmp" || ! mv -f "$tmp" "$CONFFILE"; then
    rm -f "$tmp"; return 1
  fi
  echo "OK: пресет восстановлен из архива $name"
  need_restart_note
}
