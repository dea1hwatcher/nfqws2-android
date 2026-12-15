#!/system/bin/sh
# lib/ctl/smart.sh — smart
# Smart per-network mode status, learned stats export/import/reset,
# one-shot learning, variant pinning, and quick slot benchmarking.
#
# Part of nfqws2-ctl: sourced from bin/nfqws2-ctl, nothing here runs on its own.

# ---------------------------------------------------------------- smart mode
# Shared smart.conf name prefix stream for cmd_smart_status / cmd_smart_sites
smart_conf_names_tsv() {
  sed -n 's/^#@\([a-z0-9_]*\) \([0-9]*\) \(.*\)$/N\t\1\t\2\t\3/p' "$STRATEGIES_DIR/smart.conf" 2>/dev/null
}

# Learned states: $SMART_DIR/<network>.tsv, signatures: nets.tsv, strategy labels: smart.conf (#@slot N name)
smart_valid_net() { case "$1" in ''|*[!a-z0-9-]*) return 1 ;; esac; return 0; }
# Network file format (v4): slot host cur ok err cool seen flags; ok/err are variant:weight
cmd_smart_status() { # [network — whose stats to display; defaults to active network]
  local act=0
  local net
  local off=0
  local view
  smart_active && act=1
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  [ "$net" = offline ] && off=1
  view="$net"
# Offline: display last active network profile
  local last=""
  [ "$off" = 1 ] && { last=$(cat "$SMART_NET_LAST" 2>/dev/null); view="$last"; }
  smart_valid_net "$1" && view="$1"
# Paused service: learning waits
  local s_learn="${SMART_LEARN:-1}"
  case "$s_learn" in 0|1) ;; *) s_learn=1 ;; esac
  printf '{"active":%s,"running":%s,"paused":%s,"net":"%s","view":"%s","offline":%s,"learn":%s,' \
    "$act" "$(is_running && echo 1 || echo 0)" "$([ -f "$HOME_PAUSED_FILE" ] && echo 1 || echo 0)" "$(json_str "$net")" "$(json_str "$view")" "$off" "$s_learn"
# Background learning: count of hosts learned and most recent
  printf '"bg":{'
  [ -f "$SMART_LEARN_FILE" ] && awk -F= 'NF >= 2 { k = $1; sub(/^[^=]*=/, ""); gsub(/[[:cntrl:]"\\]/, "", k); gsub(/[[:cntrl:]"\\]/, ""); printf "%s\"%s\":\"%s\"", (n++ ? "," : ""), k, $0 }' "$SMART_LEARN_FILE"
  printf '},"nets":['
# Networks: signature, host count, total successes and errors
  local first=1
  local id
  local label
  local f
  if [ -f "$SMART_DIR/nets.tsv" ]; then
    while IFS='	' read -r id label; do
      smart_valid_net "$id" || continue
      f="$SMART_DIR/$id.tsv"
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"id":"%s","label":"%s",%s,"current":%s}' "$id" "$(json_str "$label")" \
        "$( { [ -f "$f" ] && head -n 1 "$f" | grep -q '^#v[234]' && cat "$f"; } | awk -F'\t' '
          function sum(s,   a, k, i, p, r) { r = 0; k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); r += p[2] } return r }
          !/^#/ { o = sum($4); e = sum($5); if (o >= 0.5) n++; ok += o; err += e }
          END { printf "\"sites\":%d,\"ok\":%d,\"err\":%d", n, ok + 0.5, err + 0.5 }')" \
        "$(if [ "$id" = "$net" ] || { [ "$off" = 1 ] && [ "$id" = "$last" ]; }; then echo 1; else echo 0; fi)"
    done < "$SMART_DIR/nets.tsv"
  fi
  printf '],'
  # Strategy variants per network (ok, err, site count) and failing hosts
  f="$SMART_DIR/$view.tsv"
  if smart_valid_net "$view" && [ -f "$f" ] && head -n 1 "$f" | grep -q '^#v[234]'; then
# Exclude false-positive non-DPI flags from legacy formats
    local v3=0
    head -n 1 "$f" | grep -q '^#v4' && v3=1
    smart_conf_names_tsv | cat - "$f" | awk -F'\t' -v now="$(date +%s)" -v v3="$v3" '
        function get(s, v,   a, k, i, p) { k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); if (p[1] == v) return p[2] } return 0 }
        function add(s, arr, slot,   a, k, i, p) { k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); arr[slot "|" p[1]] += p[2]; seen[slot "|" p[1]] = 1 } }
        function q(s) { gsub(/[[:cntrl:]"\\]/, "", s); return s }
        # Strategy variant name: tls_cf/tls_16 share tls names; tuning: base + diff
        function bname(slot, v,   b) {
          if ((slot "|" v) in name) return name[slot "|" v]
          b = slot; sub(/_.*/, "", b)
          return name[b "|" v]
        }
        function nm(slot, v,   c) {
          if (!((slot "|" v) in mb)) return bname(slot, v)
          c = mc[slot "|" v]; gsub(/[0-9]+\./, "", c); gsub(/;/, ", ", c)
          return bname(slot, mb[slot "|" v]) " · подстройка: " c
        }
        $1 == "N" { name[$2 "|" $3] = $4; next }
        $1 == "#m" { mb[$2 "|" $3] = $4; mc[$2 "|" $3] = $5; next }
        /^#/ { next }
        function sum(s,   a, k, i, p, r) { r = 0; k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); r += p[2] } return r }
        {
          add($4, ok, $1); add($5, err, $1)
          sites[$1 "|" $3]++; seen[$1 "|" $3] = 1; slots[$1] = 1
          o = get($4, $3); e = get($5, $3)
# Success rate excluding non-DPI domains
          if (!(v3 && get($6, 0) + 0 > now + 0)) { aok += sum($4); aerr += sum($5) }
# '0:timestamp' in err column indicates non-DPI flag
          if (v3 && get($6, 0) + 0 > now + 0) { nq++; qh[nq] = $2 }
          else if (e >= 1 && e > o) { np++; ph[np] = $2; ps[np] = $1; pv[np] = $3; po[np] = o; pe[np] = e }
        }
        END {
          printf "\"top\":{"
          ns = 0
          for (s in slots) {
            printf "%s\"%s\":[", (ns++ ? "," : ""), s
            nv = 0
            for (key in seen) {
              split(key, z, "|"); if (z[1] != s) continue
              printf "%s{\"n\":%d,\"name\":\"%s\",\"ok\":%d,\"err\":%d,\"sites\":%d}", (nv++ ? "," : ""), z[2], q(nm(s, z[2])), ok[key] + 0.5, err[key] + 0.5, sites[key] + 0
            }
            printf "]"
          }
          printf "},\"problems\":["
          for (i = 1; i <= np && i <= 30; i++)
            printf "%s{\"host\":\"%s\",\"slot\":\"%s\",\"n\":%d,\"name\":\"%s\",\"ok\":%d,\"err\":%d}", (i > 1 ? "," : ""), q(ph[i]), ps[i], pv[i], q(nm(ps[i], pv[i])), po[i] + 0.5, pe[i] + 0.5
          printf "],\"nodpi\":["
          for (i = 1; i <= nq && i <= 30; i++) printf "%s\"%s\"", (i > 1 ? "," : ""), q(qh[i])
          printf "],\"acc\":{\"ok\":%d,\"err\":%d}", aok + 0.5, aerr + 0.5
        }'
  else
    printf '"top":{},"problems":[],"nodpi":[],"acc":{"ok":0,"err":0}'
  fi
  printf '}\n'
}
# Share learned state: network file -> 'name<TAB>path<TAB>[base64]'
cmd_smart_reset() {
  case "$1" in
    all) rm -f "$SMART_DIR"/*.tsv ;;
    *) smart_valid_net "$1" || { echo "Неверная сеть" >&2; return 1; }
       rm -f "$SMART_DIR/$1.tsv"
       if [ -f "$SMART_DIR/nets.tsv" ]; then
         if awk -F'\t' -v id="$1" '$1 != id' "$SMART_DIR/nets.tsv" > "$SMART_DIR/nets.tsv.tmp.$$"; then
           mv -f "$SMART_DIR/nets.tsv.tmp.$$" "$SMART_DIR/nets.tsv"
         else
           rm -f "$SMART_DIR/nets.tsv.tmp.$$"
         fi
       fi ;;
  esac
  if is_running && smart_active; then sh "$SERVICE" restart >/dev/null 2>&1; fi
  smart_net_update
  echo OK
}
# Import foreign learned network: merge new hosts without overwriting existing entries
cmd_smart_sites() {
  local f="$SMART_DIR/$1.tsv"
  local grp="${2:-all}"
  smart_valid_net "$1" || { echo "Неверная сеть" >&2; return 1; }
  case "$grp" in tls|google|quic|problems|nodpi|all) ;; *) echo "tls|google|quic|problems|nodpi|all" >&2; return 1 ;; esac
  if ! { [ -f "$f" ] && head -n 1 "$f" | grep -q '^#v4'; }; then echo '[]'; return 0; fi
  smart_conf_names_tsv | cat - "$f" | awk -F'\t' -v now="$(date +%s)" -v grp="$grp" '
      function get(s, v,   a, k, i, p) { k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); if (p[1] == v) return p[2] } return 0 }
      function q(s) { gsub(/["\\]/, "", s); return s }
      function bname(slot, v,   b) { if ((slot "|" v) in name) return name[slot "|" v]; b = slot; sub(/_.*/, "", b); return name[b "|" v] }
      function nm(slot, v,   c) {
        if (!((slot "|" v) in mb)) return bname(slot, v)
        c = mc[slot "|" v]; gsub(/[0-9]+\./, "", c); gsub(/;/, ", ", c)
        return bname(slot, mb[slot "|" v]) " · подстройка: " c
      }
      $1 == "N" { name[$2 "|" $3] = $4; next }
      $1 == "#m" { mb[$2 "|" $3] = $4; mc[$2 "|" $3] = $5; next }
      /^#/ { next }
      {
        b = $1; sub(/_.*/, "", b)
        o = get($4, $3); e = get($5, $3); nd = get($6, 0) + 0 > now + 0
        if (grp == "nodpi") { if (!nd) next }
        else if (nd) next
        else if (grp == "problems") { if (!(e >= 1 && e > o)) next }
        else if (grp != "all" && b != grp) next
        printf "%.3f\t{\"host\":\"%s\",\"slot\":\"%s\",\"n\":%d,\"name\":\"%s\",\"ok\":%d,\"err\":%d,\"e\":%d}\n", \
          (grp == "problems" ? e : o), q($2), $1, $3, q(nm($1, $3)), o + 0.5, e + 0.5, ($8 == "e")
      }' | sort -t "$(printf '\t')" -k1,1nr | head -n 300 | cut -f2- | awk 'BEGIN { printf "[" } { printf "%s%s", (NR > 1 ? "," : ""), $0 } END { print "]" }'
}
      # Legacy formats: prune unreliable non-DPI cool flags
cmd_smart_export() { # <network> [path|target_dir] [target_dir]
  local f="$SMART_DIR/$1.tsv"
  local name
  local out
  local dest_dir="$BACKUP_DIR"
  local only_path=0
  smart_valid_net "$1" && [ -f "$f" ] || { echo "$(M 'В этой сети ещё ничего не выучено' 'Nothing learned on this network yet')" >&2; return 1; }
  if [ "${2:-}" = "path" ]; then
    only_path=1
    [ -n "${3:-}" ] && dest_dir="$3"
  elif [ -n "${2:-}" ]; then
    dest_dir="$2"
  fi
  validate_target_dir "$dest_dir" || return 1
  name="nfqws2-smart-$1-$(date '+%Y%m%d-%H%M%S').tsv"
  out="$dest_dir/$name"
  cp -f "$f" "$out" || return 1
  printf '%s\t%s\t' "$name" "$out"
  [ "$only_path" = 1 ] || b64e < "$out" | tr -d '\n'
  echo
}
# Restart service to avoid in-memory state overwriting imported file
cmd_smart_import_b64() { # <base64 file data> -> added host count
  local net
  local f
  local tmp
  local src
  local n
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  smart_valid_net "$net" || { echo "$(M 'Сеть ещё не определена — подключитесь к сети' 'The network is not known yet — connect first')" >&2; return 1; }
  mkdir -p "$SMART_DIR" "$STATE_DIR" || return 1
  src="$STATE_DIR/smart_import.$$"; f="$SMART_DIR/$net.tsv"; tmp="$f.imp.$$"
  raw="$STATE_DIR/smart_import_raw.$$"
  if ! b64d "$1" > "$raw"; then rm -f "$raw"; echo "Invalid base64" >&2; return 1; fi
  tr -d '\r' < "$raw" > "$src"
  rm -f "$raw"
  case "$(head -n 1 "$src")" in
    '#v4'*) ;;
    '#v2'*|'#v3'*)
# Background training: probe a random site via service.sh smartkill
      { printf '#v4 slot\thost\tcur\tok\terr\tcool\tseen\tflags\n'
        sed '1d' "$src" | awk -F'\t' -v OFS='\t' '{
          if ($6 != "") {
            n = split($6, a, ","); o = ""
            for (i = 1; i <= n; i++) if (a[i] !~ /^0:/) o = o (o == "" ? "" : ",") a[i]
            $6 = o
          }
          print }'; } > "$src.mig" && mv -f "$src.mig" "$src" ||
        { rm -f "$src" "$src.mig"; return 1; }
      ;;
    *) rm -f "$src"; echo "$(M 'Это не файл обучения умного режима' 'Not a smart mode learning file')" >&2; return 1 ;;
  esac
  { [ -f "$f" ] && head -n 1 "$f" | grep -q '^#v4'; } || printf '#v4 slot\thost\tcur\tok\terr\tcool\tseen\tflags\n' > "$f"
  awk -F'\t' -v OFS='\t' -v cnt="$tmp.n" '
    function ids(slot, s,   a, k, i, p) { k = split(s, a, ","); for (i = 1; i <= k; i++) { split(a[i], p, ":"); if (p[1] + 0 > mx[slot]) mx[slot] = p[1] + 0 } }
    function rid(slot, v) { if (v + 0 <= 100) return v; return ((slot "|" v) in map) ? map[slot "|" v] : "" }
    function remap(slot, s,   a, k, i, p, out, x) {
      k = split(s, a, ","); out = ""
      for (i = 1; i <= k; i++) { split(a[i], p, ":"); x = rid(slot, p[1]); if (x != "") out = out (out == "" ? "" : ",") x ":" p[2] }
      return out
    }
    FNR == 1 { file++; if (file == 1) print; next }
    file == 1 {
      print
      if ($1 == "#m") { mk[$2 "|" $4 "|" $5] = $3; if ($3 + 0 > mx[$2]) mx[$2] = $3 + 0 }
      else if ($0 !~ /^#/) { have[$1 "|" $2] = 1; if ($3 + 0 > mx[$1]) mx[$1] = $3 + 0; ids($1, $4); ids($1, $5) }
      next
    }
    $1 == "#m" {
      k = $2 "|" $4 "|" $5
      if (!(k in mk)) {
        if (mx[$2] < 100) mx[$2] = 100
        mk[k] = ++mx[$2]
        print "#m", $2, mk[k], $4, $5, $6
      }
      map[$2 "|" $3] = mk[k]
      next
    }
    /^#/ || NF < 7 { next }
    !(($1 "|" $2) in have) {
      have[$1 "|" $2] = 1
      c = rid($1, $3); if (c == "") c = 1
      print $1, $2, c, remap($1, $4), remap($1, $5), "", $7, $8
      n++
    }
    END { print n + 0 > cnt }
  ' "$f" "$src" > "$tmp" && mv -f "$tmp" "$f"
  n=$(cat "$tmp.n" 2>/dev/null); rm -f "$src" "$tmp" "$tmp.n"
# Smart mode site key (matches lua site_key): 2 levels, or 3 for shared TLDs
  if is_running && smart_active; then sh "$SERVICE" restart >/dev/null 2>&1; fi
  echo "${n:-0}"
}
# smart-apply-variant <slot> <v> [host]
# Pin variant for host or set as starting variant for current network
cmd_smart_learn_once() {
  local tool
  local kind
  local bin
  local h
  local r
  local n=0
  local ok=0
  [ "$(cat "$SMART_NET_FILE" 2>/dev/null)" = offline ] && return 0
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  [ "$kind" = none ] && return 0
  h=$({ grep -hv -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$MODDIR/defaults/smart-learn.list" \
        "$LISTS_DIR/probe_hosts.list" "$LISTS_DIR/user.list" "$LISTS_DIR/auto.list" 2>/dev/null; } |
      tr -d '\r' | awk '$1 !~ /[*^$]/ && $1 ~ /\./ && !seen[$1]++ { print $1 }' |
      awk -v seed="$$$(date +%s)" 'BEGIN { srand(seed % 2147483647) } { a[NR] = $1 } END { if (NR) print a[int(rand() * NR) + 1] }')
  [ -n "$h" ] || return 0
  [ -f "$SMART_LEARN_FILE" ] && { n=$(sed -n 's/^n=//p' "$SMART_LEARN_FILE"); ok=$(sed -n 's/^ok=//p' "$SMART_LEARN_FILE"); }
  setup_probe_app_rule
  trap 'cleanup_probe_app_rule' EXIT
  trap 'trap - EXIT; cleanup_probe_app_rule; exit 130' INT TERM
  r=$(probe_attempt "$kind" "$bin" "$h" </dev/null)
  trap - EXIT INT TERM
  cleanup_probe_app_rule
  n=$((${n:-0} + 1)); case "$r" in ok*) ok=$((${ok:-0} + 1)) ;; esac
  { printf 'n=%s\nok=%s\nlast=%s\nt=%s\n' "$n" "${ok:-0}" "$h" "$(date +%s)" > "$SMART_LEARN_FILE.tmp.$$" && mv -f "$SMART_LEARN_FILE.tmp.$$" "$SMART_LEARN_FILE"; } || rm -f "$SMART_LEARN_FILE.tmp.$$"
}

smart_variant_name() { # <slot> <v> -> variant name
  local slot="$1"
  local v="$2"
  local name=""
  name=$(sed -n "s/^#@${slot}[[:space:]][[:space:]]*${v}[[:space:]][[:space:]]*//p" "$STRATEGIES_DIR/smart.conf" 2>/dev/null | tr -d '\r')
  [ -z "$name" ] && name="Вариант #$v"
  printf '%s' "$name"
}

smart_site_key() {
  printf '%s' "$1" | awk '
    BEGIN {
      split("co com net org gov edu ac or ne go ltd plc gen nic mil biz info me in", a, " ")
      for (i in a) sld2[a[i]] = 1
      split("msk.ru spb.ru workers.dev pages.dev github.io herokuapp.com appspot.com vercel.app netlify.app web.app firebaseapp.com blogspot.com cloudfront.net azurewebsites.net", b, " ")
      for (i in b) shared[b[i]] = 1
    }
    {
      h = $0
      if (h ~ /^[0-9.]+$/ || h ~ /:/) { print h; exit }
      n = split(h, p, ".")
      if (n <= 2) { print h; exit }
      two = p[n-1] "." p[n]
      if (two in shared || ((p[n-1] in sld2) && length(p[n]) == 2)) { print p[n-2] "." two; exit }
      print two
    }'
}

cmd_smart_apply_variant() {
  local slot="${1:-tls}"
  local v="$2"
  local host="${3:-}"
  case "$slot" in ''|*[!a-z0-9_]*) echo "Неверный слот" >&2; return 1 ;; esac
  case "$v" in ''|*[!0-9]*) echo "Неверный вариант" >&2; return 1 ;; esac
  local net
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  { [ -z "$net" ] || [ "$net" = "offline" ]; } && net=$(cat "$SMART_NET_LAST" 2>/dev/null)
  { [ -z "$net" ] || [ "$net" = "offline" ]; } && net="default"
  smart_valid_net "$net" || { echo "Неверная сеть" >&2; return 1; }

  local f="$SMART_DIR/$net.tsv"
  mkdir -p "$SMART_DIR"
  { [ -f "$f" ] && head -n 1 "$f" | grep -q '^#v4'; } || printf '#v4 slot\thost\tcur\tok\terr\tcool\tseen\tflags\n' > "$f"

  local now_ts; now_ts=$(date +%s)
  local tmp="$f.tmp.$$"

  local targets=""
  if [ -n "$host" ]; then
    local h_clean
    h_clean=$(smart_site_key "$(domain_norm "$host")")
    [ -n "$h_clean" ] || h_clean="$host"
    targets="$h_clean"
  else
    case "$slot" in
      google) targets="youtube.com googlevideo.com" ;;
      quic)   targets="youtube.com" ;;
      *)      targets="x.com instagram.com rutracker.org" ;;
    esac
  fi

  local ah
  for ah in $targets; do
    awk -F'\t' -v OFS='\t' -v s="$slot" -v h="$ah" -v v="$v" -v t="$now_ts" '
      BEGIN { found = 0 }
      $1 == s && $2 == h {
        found = 1
        $3 = v
        if ($4 == "") $4 = v ":3.0"
        else if ($4 !~ "(^|,)" v ":") $4 = $4 "," v ":3.0"
        $7 = t
        $8 = "e"
        print; next
      }
      { print }
      END {
        if (!found) {
          print s, h, v, v ":3.0", "", "", t, "e"
        }
      }
    ' "$f" > "$tmp" && mv -f "$tmp" "$f"
  done

  if is_running && smart_active; then sh "$SERVICE" restart >/dev/null 2>&1; fi
  log_msg "smart mode: pinned variant $slot #$v ($([ -n "$host" ] && echo "$host" || echo "network leader $net"))"
  echo OK
}

# Rapid testing of smart mode slot variants without service restart
# smart-bench [domain] [slot]
cmd_smart_bench() {
  local target_domain="${1:-}"
  local slot_arg="${2:-}"
  local tool
  local kind
  local bin
  tool=$(probe_tool); kind="${tool%% *}"; bin="${tool#* }"
  printf 'tool\t%s\n' "$kind"
  [ "$kind" = "none" ] && { echo done; return 0; }

  if ! is_running || ! smart_active; then
    echo "Умный режим не запущен" >&2
    return 1
  fi
  local net
  net=$(cat "$SMART_NET_FILE" 2>/dev/null)
  [ "$net" = "offline" ] && { echo "Нет сети (offline)" >&2; return 1; }

  local slot="tls"
  if [ -n "$slot_arg" ]; then
    slot="$slot_arg"
  elif [ -n "$target_domain" ]; then
    case "$target_domain" in
      *youtube*|*googlevideo*) slot="google" ;;
      *) slot="tls" ;;
    esac
  fi
  case "$slot" in ''|*[!a-z0-9_]*) echo "Неверный слот" >&2; return 1 ;; esac

  local bench_key="#@bench-$slot"
  local cand_spec
  cand_spec=$(sed -n "s/^${bench_key}[[:space:]]*//p" "$STRATEGIES_DIR/smart.conf" 2>/dev/null | tr -d '\r')
  local candidates=""
  if [ -n "$cand_spec" ]; then
    candidates=$(echo "$cand_spec" | awk -F, '{
      for (i = 1; i <= NF; i++) {
        if (split($i, r, "-") == 2) {
          for (j = r[1] + 0; j <= r[2] + 0; j++) printf "%d ", j
        } else if ($i ~ /^[0-9]+$/) {
          printf "%d ", $i + 0
        }
      }
    }')
  fi
  if [ -z "$candidates" ]; then
    case "$slot" in
      google) candidates="1 2 6 15 34 41 43 44" ;;
      quic) candidates="1 2 3 4 6 7 8 9 10 11" ;;
      *) candidates="1 8 9 15 23 39" ;;
    esac
  fi

  local targets=""
  if [ -n "$target_domain" ]; then
    target_domain=$(printf '%s' "$target_domain" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#/.*##; s/:[0-9]*$//; s/^www\.//')
    target_domain=$(resolve_probe_target "$target_domain")
    targets="$target_domain"
  else
    case "$slot" in
      google) targets="www.youtube.com $(resolve_probe_target 'googlevideo.com')" ;;
      quic) targets="www.youtube.com" ;;
      *) targets="x.com instagram.com rutracker.org" ;;
    esac
  fi

  local total_variants
  total_variants=$(printf '%s\n' $candidates | wc -w | tr -d ' ')
  [ "$total_variants" -eq 0 ] && { echo "Нет вариантов для тестирования" >&2; return 1; }

  mkdir -p "$STATE_DIR"
  echo "$$" > "$STATE_DIR/probe.pid"
  echo "1 $$" > "$STATE_DIR/smart_bench"
  : > "$STATE_DIR/smart_bench.seen"

  smart_bench_cleanup() {
    rm -f "$STATE_DIR/probe.pid" "$STATE_DIR/smart_bench" "$STATE_DIR/smart_bench.0" "$STATE_DIR/smart_bench.seen"
    cleanup_probe_app_rule
  }
  trap 'trap - EXIT; smart_bench_cleanup; exit 130' INT TERM
  trap 'smart_bench_cleanup' EXIT

  setup_probe_app_rule

  printf 'SMART_BENCH_START\t%s\t%s\t%s\n' "$total_variants" "$slot" "$(echo $targets | tr ' ' ',')"

  local v_idx=0
  local best_v=""
  local best_name=""
  local best_ok=0
  local best_total=0
  local best_ms=99999
  local proto=3
  [ "$slot" = "quic" ] && proto=4

  for v in $candidates; do
    local v_name
    v_name=$(smart_variant_name "$slot" "$v")
    printf 'SMART_BENCH_RUN\t%s\t%s\t%s\t%s\n' "$v_idx" "$v" "$v_name" "$total_variants"

    local ok_cnt=0
    local total_cnt=0
    local sum_ms=0
    local fail_reasons=""

    for tgt in $targets; do
      local now_ts; now_ts=$(date +%s)
      local host_part="${tgt%%/*}"
      printf '%s %s %s\n' "$host_part" "$v" "$now_ts" > "$STATE_DIR/smart_bench.0"

      total_cnt=$((total_cnt + 1))
      local res
      res=$(probe_attempt "$kind" "$bin" "$tgt" "$proto")
      local st="${res%% *}"
      local detail="${res#* }"
      if [ "$st" = "ok" ]; then
        ok_cnt=$((ok_cnt + 1))
        sum_ms=$((sum_ms + ${detail:-0}))
      else
        fail_reasons="$fail_reasons $detail"
      fi
    done

    local avg_ms=0
    [ "$ok_cnt" -gt 0 ] && avg_ms=$((sum_ms / ok_cnt))

    local top_fail="-"
    if [ -n "$fail_reasons" ]; then
      top_fail=$(printf '%s\n' $fail_reasons | sort | uniq -c | sort -nr | head -1 | awk '{print $2}')
      [ -z "$top_fail" ] && top_fail="-"
    fi

    # Collateral-damage gate: verify a control domain does not break under winning candidates.
    local collateral_fail=0
    local col_host="${BENCH_COLLATERAL_HOST-example.com}"
    local col_proto="$proto"
    if [ "$proto" = "4" ] && [ -z "${BENCH_COLLATERAL_HOST:-}" ]; then
      col_proto=3
    fi
    if [ "$ok_cnt" -gt 0 ] && [ -n "$col_host" ] && [ "$col_host" != "-" ]; then
      col_host=$(printf '%s' "$col_host" | tr 'A-Z' 'a-z' | sed 's#^[a-z]*://##; s#/.*##; s/:[0-9]*$//; s/^www\.//')
      case " $targets " in
        *" $col_host "*) ;;
        *)
          local col_ts
          col_ts=$(date +%s)
          printf '%s %s %s\n' "$col_host" "$v" "$col_ts" > "$STATE_DIR/smart_bench.0"
          local col_res
          local col_st
          col_res=$(probe_attempt "$kind" "$bin" "$col_host" "$col_proto")
          rm -f "$STATE_DIR/smart_bench.0"
          col_st="${col_res%% *}"
          if [ "$col_st" != "ok" ]; then
            collateral_fail=1
            top_fail="collateral:$col_host"
          fi
          ;;
      esac
    fi

    printf 'SMART_BENCH_RES\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$v_idx" "$v" "$v_name" "$ok_cnt" "$total_cnt" "$avg_ms" "$top_fail"

    if [ "$collateral_fail" -eq 0 ] && { [ "$ok_cnt" -gt "$best_ok" ] || { [ "$ok_cnt" -eq "$best_ok" ] && [ "$best_ok" -gt 0 ] && [ "$avg_ms" -lt "$best_ms" ]; }; }; then
      best_ok="$ok_cnt"
      best_total="$total_cnt"
      best_ms="$avg_ms"
      best_v="$v"
      best_name="$v_name"
    fi

    v_idx=$((v_idx + 1))
  done

  if [ -n "$best_v" ] && [ "$best_ok" -gt 0 ] && [ -z "$target_domain" ]; then
    local j_targets=""
    local j_ok=0
    local j_tot=0
    local j_ts
    j_ts=$(date +%s)
    case "$slot" in
      tls) j_targets="gateway.discord.gg www.youtube.com" ;;
      google) j_targets="discord.com x.com" ;;
      quic) j_targets="www.youtube.com" ;;
    esac
    if [ -n "$j_targets" ]; then
      for jh in $j_targets; do
        j_tot=$((j_tot + 1))
        if [ "$jh" = "gateway.discord.gg" ] && [ "$slot" = "tls" ]; then
          printf '%s %s %s\n' "$jh" "$best_v" "$j_ts" > "$STATE_DIR/smart_bench.0"
        else
          rm -f "$STATE_DIR/smart_bench.0"
        fi
        local j_res
        j_res=$(probe_attempt "$kind" "$bin" "$jh" 3)
        if [ "${j_res%% *}" = "ok" ]; then
          j_ok=$((j_ok + 1))
        fi
      done
      rm -f "$STATE_DIR/smart_bench.0"
      local j_st="partial"
      [ "$j_ok" -eq "$j_tot" ] && j_st="ok"
      printf 'SMART_BENCH_JOINT\t%s\t%s/%s\n' "$j_st" "$j_ok" "$j_tot"
    fi
  fi

  smart_bench_cleanup
  trap - EXIT INT TERM

  [ -z "$best_v" ] && { best_v="-"; best_name="-"; }
  printf 'SMART_BENCH_BEST\t%s\t%s\t%s\t%s\t%s\t%s\n' "$slot" "$best_v" "$best_name" "$best_ok" "$best_total" "$best_ms"
}
