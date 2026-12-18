#!/bin/sh
# Data-integrity tests: the shipped configs, lists, blobs and metadata must stay
# mutually consistent. These need no sandbox and no Android tools — they only
# read the repository, so they are cheap and run first.

HERE=$(cd "$(dirname "$0")" && pwd)
TESTS_DIR=$(cd "$HERE/.." && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
. "$TESTS_DIR/lib/harness.sh"

# ── shell syntax ──────────────────────────────────────────────────────────────
section "shell syntax"

SCRIPTS="action.sh boot-completed.sh customize.sh post-fs-data.sh service.sh uninstall.sh bin/nfqws2-ctl system/bin/nfqws2-ctl system/bin/zapret2-start system/bin/zapret2-stop system/bin/zapret2-restart system/bin/zapret2-status system/bin/zapret2-rollback system/bin/zapret2-bench"
# The shell library and nfqws2-ctl are split by domain; lib/common.sh and
# bin/nfqws2-ctl act as the aggregators/entrypoints.
LIB_FILES=$(cd "$REPO_DIR" && ls lib/*.sh)
CTL_FILES=$(cd "$REPO_DIR" && ls lib/ctl/*.sh)
SCRIPTS="$SCRIPTS $LIB_FILES $CTL_FILES"
lib_has() { grep -h "$1" "$REPO_DIR"/lib/*.sh | wc -l | tr -d ' '; }
ctl_has() { grep -h "$1" "$REPO_DIR/bin/nfqws2-ctl" "$REPO_DIR"/lib/ctl/*.sh | wc -l | tr -d ' '; }
lib_def() { grep -l "^$1()" "$REPO_DIR"/lib/*.sh 2>/dev/null | head -n 1; }
for f in $SCRIPTS; do
  sh -n "$REPO_DIR/$f" 2>/dev/null
  assert_rc 0 $? "$f parses under sh"
done
for f in $SCRIPTS; do
  dash -n "$REPO_DIR/$f" 2>/dev/null
  assert_rc 0 $? "$f parses under dash"
done

# ── lua syntax ────────────────────────────────────────────────────────────────
section "lua syntax"

lua_files=$(cd "$REPO_DIR" && ls lua/*.lua 2>/dev/null)
lua_count=0
for f in $lua_files; do
  lua_count=$((lua_count + 1))
done
assert_ge "$lua_count" 11 "all 11+ lua modules are present ($lua_count found)"

if command -v luac >/dev/null 2>&1; then
  for f in "$REPO_DIR"/lua/*.lua; do
    luac -p "$f" >/dev/null 2>&1
    assert_rc 0 $? "${f##*/} parses under luac"
  done
else
  _ok "luac not available on host, skipping luac -p (runs in CI)"
fi

section "line endings"

# Android's sh reads a CRLF script as garbage ("\r: not found" on every line).
# The check covers every shipped text file, not just the scripts: an editor on
# Windows will happily save index.html or a config as CRLF too, and the repo
# pins LF.
TEXT_FILES="$SCRIPTS module.prop LICENSE README.md README_EN.md webroot/index.html webroot/config.json upstreams.json java/pkglist/com/deathwatcher/PkgList.java java/pkglist/com/deathwatcher/DotProbe.java tests/java/com/deathwatcher/DotProbeTest.java .github/scripts/build-pkglist.sh"
TEXT_FILES="$TEXT_FILES $(cd "$REPO_DIR" && ls lists/*.list defaults/lists/*.list defaults/*.conf \
                                            strategies/*.conf lua/*.lua strategy-catalogs/*.list 2>/dev/null)"

# Both checks run in one pass over the whole set, not one process per file. That
# is not a micro-optimisation: on Windows/Git Bash a single process spawn costs
# about 0.3 s, and the per-file loops here (72 files x up to five commands each)
# were spending over a minute on their own.
files=""; nonempty=""
for f in $TEXT_FILES; do
  p="$REPO_DIR/$f"
  [ -f "$p" ] || continue
  files="$files $p"
  [ -s "$p" ] && nonempty="$nonempty $p"
done
nfiles=$(printf '%s' "$files" | wc -w | tr -d ' ')

# Counting CRs with od, not grep or awk. Both of those open files in text mode
# here, and the CR is gone before the pattern is applied — that is how this check
# passed for as long as it did without ever looking at a real CR (T1 in the
# 2026-10-05 review). od reads binary. Verified against a file that really has
# CRLF. One `cat | od | grep` covers every file; the per-file pass runs only when
# something was found, and that is when naming the offenders matters.
crlf=""
if [ "$(cat $files | od -An -c | grep -c '\\r')" != "0" ]; then
  for f in $files; do
    [ "$(od -An -c "$f" | grep -c '\\r')" = "0" ] || crlf="$crlf ${f#"$REPO_DIR/"}"
  done
fi
assert_eq "" "$(printf '%s' "$crlf" | sed 's/^ *//')" \
  "every text file is LF-only ($nfiles files checked)"

# POSIX text files end with a newline. Without one, anything appended to the file
# lands on the last line: `echo x >> conf` would produce `LOG_LEVEL=0x`. 26 of
# the shipped files were missing it — every strategy but two, and config.json.
#
# `tail -c 1` over several files prints its own `==> name <==` headers, so one
# call covers the set: a non-empty line right after a header means that file does
# not end with a newline. Empty files are skipped — they have no last byte.
no_final_nl=$(tail -c 1 $nonempty 2>/dev/null | awk '
  /^==> /{ f=$2; next }
  { if (f != "" && length($0) > 0) print f; f="" }' \
  | sed "s#$REPO_DIR/##g" | tr '\n' ' ')
assert_eq "" "$(printf '%s' "$no_final_nl" | sed 's/^ *//; s/ *$//')" \
  "every text file ends with a newline ($nfiles files checked)"

# ── module.prop ───────────────────────────────────────────────────────────────
section "module.prop"

PROP="$REPO_DIR/module.prop"
for key in id name version versionCode author description; do
  assert_match "$(cat "$PROP")" "^$key=" "module.prop declares $key"
done
assert_match "$(sed -n 's/^version=//p' "$PROP")" '^v[0-9]+\.[0-9]+\.[0-9]+$' "version looks like vX.Y.Z"
assert_match "$(sed -n 's/^versionCode=//p' "$PROP")" '^[0-9]+$' "versionCode is numeric"
assert_eq "$(sed -n 's/^id=//p' "$PROP")" "nfqws2-android" "id matches the module directory name"

# ── configs ───────────────────────────────────────────────────────────────────
section "shipped configs"

assert_file "$REPO_DIR/defaults/nfqws2.conf" "defaults/nfqws2.conf exists"

for f in "$REPO_DIR"/defaults/nfqws2.conf "$REPO_DIR"/strategies/*.conf; do
  b="${f##*/}"
  out=$(awk '/`/ { print "backtick" } /\$\(/ { print "cmdsubst" }' "$f")
  if [ -z "$out" ]; then _ok "$b has no backticks or command substitution"
  else _fail "$b contains forbidden syntax: $out"; fi
done

# ── shipped presets stay runnable ─────────────────────────────────────────────
section "shipped presets stay runnable"

# fake without a blob raises 'blob' arg required, which aborts the whole Lua
# chain for that packet: such an instance never desynchronises anything
bad_fake=$(grep -hv '^[[:space:]]*#' "$REPO_DIR/defaults/nfqws2.conf" "$REPO_DIR"/strategies/*.conf |
  grep -o -- '--lua-desync=fake:[^ ]*' | grep -v 'blob=' || true)
assert_eq "" "$bad_fake" "every fake instance names a blob"

# fool=<name> is looked up with _G[], so an unknown name throws in apply_fooling
fool_list=$(grep -hov -- 'fool=[A-Za-z0-9_]*' "$REPO_DIR/defaults/nfqws2.conf" "$REPO_DIR"/strategies/*.conf |
  sed 's/^fool=//' | sort -u)
fn_list=$(grep -ho '^function [A-Za-z0-9_]*' "$REPO_DIR"/lua/*.lua | sed 's/^function //' | sort -u)
missing_fool=$(printf '%s\n' "$fool_list" | while IFS= read -r n; do
  [ -n "$n" ] || continue
  printf '%s\n' "$fn_list" | grep -qx "$n" || printf '%s ' "$n"
done)
assert_eq "" "$missing_fool" "every fool= names a defined Lua function"

# Helpers that insert bytes in front of the request change the payload length
# without moving the socket's sequence numbers, so a keep-alive stream
# desynchronises once the server acknowledges the inserted bytes.
shifting=$(grep -hE -- 'http_(garbage_prefix|pipeline_fake|pipeline_fake_v2|header_shuffle|methodeol_safe|multi_crlf|mixed_prefix|xpadding|simple_bypass|fake_continuation|fake_xhost|inject_safe_header|oob_prefix|space_prefix|lf_prefix|tab_prefix|absolute_url)' \
  "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null || true)
assert_eq "" "$shifting" "the catalog ships no payload-shifting HTTP helpers"

zapret1_syntax=$(grep -hnEv '^[[:space:]]*#' \
  "$REPO_DIR/defaults/nfqws2.conf" "$REPO_DIR"/strategies/*.conf "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null \
  | grep -E '(^|[: ])fooling=|repeats=[0-9]+-|badseq_increment=' || true)
assert_eq "" "$zapret1_syntax" "presets and catalogs use zapret2 syntax (no fooling=, range repeats, or badseq_increment)"

native_badseq=$(grep -hv '^[[:space:]]*#' \
  "$REPO_DIR/defaults/nfqws2.conf" "$REPO_DIR"/strategies/*.conf "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null \
  | grep -Eo -- '--lua-desync=(fake|hostfakesplit|hostfakesplit_alt|multisplit|multidisorder|fakedsplit|fakeddisorder):[^ "]*' \
  | grep -E ':(badseq|md5sig)(:|$)' || true)
assert_eq "" "$native_badseq" "native zapret2 desync functions do not use zapret1 badseq/md5sig flags"

assert_no_file "$REPO_DIR/lua/silent-drop-detector.lua" \
  "the never-loaded silent-drop detector is gone"

# ── strategy references ───────────────────────────────────────────────────────
section "strategy references resolve"

# One grep over every file rather than a grep+sed+sort per file: -H makes it print
# the file name itself. The per-file version spent about 170 process spawns here,
# which is a minute of wall clock on Windows for what is a handful of matches.
missing_blobs=0
missing_lists=0
seen_b=""
for r in $(grep -Ho '\$BLOBS_DIR/[A-Za-z0-9_.-]*' \
             "$REPO_DIR"/defaults/nfqws2.conf "$REPO_DIR"/strategies/*.conf 2>/dev/null); do
  f=${r%%:*}; b=${r#*:}; b=${b#\$BLOBS_DIR/}
  case " $seen_b " in *" $b "*) continue ;; esac
  seen_b="$seen_b $b"
  [ -f "$REPO_DIR/blobs/$b" ] && continue
  missing_blobs=$((missing_blobs + 1))
  _fail "${f##*/} references missing blob $b"
done

seen_l=""
for r in $(grep -Ho '\$LISTS_DIR/[A-Za-z0-9_.-]*' \
             "$REPO_DIR"/defaults/nfqws2.conf "$REPO_DIR"/strategies/*.conf 2>/dev/null); do
  f=${r%%:*}; l=${r#*:}; l=${l#\$LISTS_DIR/}
  case " $seen_l " in *" $l "*) continue ;; esac
  seen_l="$seen_l $l"
  [ -f "$REPO_DIR/lists/$l" ] || [ -f "$REPO_DIR/defaults/lists/$l" ] || {
    missing_lists=$((missing_lists + 1))
    _fail "${f##*/} references missing list $l"
  }
done
[ "$missing_blobs" = 0 ] && _ok "every referenced blob exists directly in blobs/"
[ "$missing_lists" = 0 ] && _ok "every referenced list exists"

# nfqws2 rejects a hostlist registered twice in one profile: RegisterHostlist_
# checks the profile's collection first. MODE_AUTO used to append $MODE_ALL to
# $MODE_LIST even when MODE_LIST already carried the same --hostlist-exclude
# files, so every strategy ported from nfqws-menu-openwrt failed validation
# with "failed to register hostlist .../exclude.list".
duplicate_modes=$(awk '
  FILENAME != prev { if (list && auto) print prev; prev=FILENAME; list=0; auto=0; inlist=0 }
  /^MODE_LIST="/ { inlist=1 }
  /^MODE_ALL="/ { inlist=0 }
  inlist && /--hostlist-exclude=/ { list=1 }
  /^MODE_AUTO="/ && /\$MODE_ALL/ { auto=1 }
  END { if (list && auto) print prev }
' "$REPO_DIR"/strategies/*.conf)
assert_eq "" "$duplicate_modes" "AUTO mode never repeats a MODE_LIST exclude hostlist"

bad_iface=""
for f in "$REPO_DIR"/defaults/nfqws2.conf "$REPO_DIR"/strategies/*.conf; do
  [ -f "$f" ] || continue
  if grep -q '^IFACE_EXCLUDE=' "$f" && ! grep -qE '^IFACE_EXCLUDE=.*awg\+' "$f"; then
    bad_iface="$bad_iface ${f##*/}"
  fi
done
assert_eq "" "$(printf '%s' "$bad_iface" | sed 's/^ *//')" "every config declaring IFACE_EXCLUDE includes modern VPN interfaces (awg+)"

# ── rewriting keenetic paths has one definition ────────────────────────────────
section "keenetic path rewriting"

# The rewrite rule used to be copy-pasted three times (norm_args, set_strategy,
# render_import_merged) and drifted by quoting: two copies expanded the
# variables, one wrote the reference. Keep it to one place.
assert_eq "1" "$(lib_has '^rewrite_keenetic_paths()')" \
  "rewrite_keenetic_paths is defined exactly once"
assert_eq "0" "$(ctl_has 'opt/etc/nfqws2')" \
  "the ctl has no private copy of the rewrite rule"
assert_ge "$(lib_has 'rewrite_keenetic_paths')" 1 \
  "the library calls the shared function"
assert_eq "refs" "$(grep -ho 'rewrite_keenetic_paths refs' "$REPO_DIR"/lib/*.sh | sed 's/.* //')" \
  "the config preview asks for the reference form explicitly"
RW_CONF=$(lib_def rewrite_keenetic_paths)
assert_contains "$(awk '/^rewrite_keenetic_paths\(\)/,/^}/' "$RW_CONF")" \
  's#/opt/etc/nfqws2/lua#' "rewrite_keenetic_paths includes /opt/etc/nfqws2/lua rule"
assert_lt \
  "$(awk '/^rewrite_keenetic_paths\(\)/,/^}/' "$RW_CONF" | grep -n '/opt/etc/nfqws2/lua#' | cut -d: -f1)" \
  "$(awk '/^rewrite_keenetic_paths\(\)/,/^}/' "$RW_CONF" | grep -n '/opt/etc/nfqws2#' | cut -d: -f1)" \
  "the lua rule still precedes the generic /opt/etc/nfqws2 rule"

# Paths and directories belong to the library; the ctl sources it and must not
# restate the same values (they used to drift silently when one side changed).
for v in STRATEGIES_DIR USER_STRATEGIES_DIR; do
  assert_eq "1" "$(lib_has "^$v=")" "$v is defined once in the library"
  assert_eq "0" "$(ctl_has "^$v=")" "the ctl does not redeclare $v"
done

# ── config keys are actually read ─────────────────────────────────────────────
section "config keys are read"

# A key nothing reads is a lie in the config file: it looks like a setting and
# changes nothing. SAFE_START and CONFIG_VERSION both sat in all 28 configs that
# way — no version of the code ever read either (`git log -S <key> -- lib bin
# service.sh` is empty for both) — so both were removed. This keeps the next one
# from appearing.
#
# A key counts as read if the code expands it *or* a config does: strategies
# compose their own helpers, e.g. MartinBacker builds $ARGS_BLOCK16 and uses it
# twice in the same file, and defaults/nfqws2.conf composes $MODE_AUTO.
cfg_files=$(ls "$REPO_DIR"/defaults/nfqws2.conf "$REPO_DIR"/strategies/*.conf 2>/dev/null)
cfg_keys=$(grep -hoE '^[A-Z_][A-Z0-9_]*=' $cfg_files 2>/dev/null | tr -d '=' | sort -u)
unread=""
for k in $cfg_keys; do
  if ! grep -qE "\\\$$k\\b|\\\$\{$k[:=}]" \
        "$REPO_DIR"/lib/*.sh "$REPO_DIR"/lib/ctl/*.sh "$REPO_DIR/bin/nfqws2-ctl" "$REPO_DIR/service.sh" \
        $cfg_files 2>/dev/null; then
    unread="$unread $k"
  fi
done
assert_eq "" "$(printf '%s' "$unread" | sed 's/^ *//')" \
  "every config key is read somewhere ($(printf '%s' "$cfg_keys" | wc -w | tr -d ' ') keys checked)"

# ── the wake lock name is pinned to the module id ─────────────────────────────
section "wake lock name matches the module id"

# Acquiring, releasing and the doctor's check all write and read one string in
# /sys/power/wake_lock. If they ever disagree the lock is never released, and a
# named wake lock in the kernel is not tied to a process: the phone would not
# sleep until reboot. So the name is module.prop's id, and nothing else.
mod_id=$(sed -n 's/^id=//p' "$REPO_DIR/module.prop")
assert_eq "nfqws2-android" "$mod_id" "module.prop declares the expected id"
assert_eq "2" "$(lib_has "\"$mod_id\"")" \
  "acquire_wakelock and release_wakelock both use the module id"
assert_eq "1" "$(ctl_has "\"$mod_id\"")" \
  "the doctor checks the same name"
assert_eq "1" "$(grep -c "echo $mod_id " "$REPO_DIR/uninstall.sh")" \
  "uninstall releases the same name"

# The legacy lock name must never come back: nothing would release it.
assert_eq "0" "$(grep -rl "nfqws2-magisk" "$REPO_DIR/bin" "$REPO_DIR/lib" "$REPO_DIR/service.sh" "$REPO_DIR/uninstall.sh" "$REPO_DIR/webroot" 2>/dev/null | wc -l | tr -d ' ')" \
  "nothing refers to the legacy name"

# ── uninstall.sh ──────────────────────────────────────────────────────────────
section "uninstall"

# uninstall.sh is deliberately not executed by the suite: it calls kill, and the
# harness stubs iptables/rm/nfqws2 but not kill, so a real pid in the sandbox
# pidfile would take down a real process. These are static checks instead.
#
# `kill "$(cat pidfile)"` becomes `kill ""` when the file is gone — the error is
# suppressed, but the intent is invisible. The pid has to be read and checked.
assert_eq "0" "$(grep -c 'kill "\$(cat' "$REPO_DIR/uninstall.sh")" \
  "uninstall does not kill a pid it has not checked"
assert_contains "$(cat "$REPO_DIR/uninstall.sh")" '[ -n "$wpid" ]' \
  "uninstall checks the watchdog pid before killing it"
assert_contains "$(cat "$REPO_DIR/uninstall.sh")" 'rm -rf /data/adb/nfqws2/state' \
  "uninstall still clears the state directory"

# ── no A && B || C in the library ─────────────────────────────────────────────
section "conditional chains"

# `A && B || C` runs C when B fails, which is almost never what was meant: the
# two sites that had it would have created an empty user_extra.list instead of a
# copy, and rotated a log instead of truncating it. In bin/nfqws2-ctl the same
# shape is the doctor's `row ok … || row fail …` idiom, where the middle command
# is a printf that cannot fail, so the check covers the library only.
# Comments are skipped: the fixes document the pattern they removed, quoting it.
assert_eq "0" "$(grep -hv '^[[:space:]]*#' "$REPO_DIR"/lib/*.sh | grep -c '&& .*|| ')" \
  "the shell library has no A && B || C chains outside comments"

# ── the two lists of lists differ only by auto ────────────────────────────────
section "install and reset cover the same lists, minus auto"

# customize.sh seeds all six at install time; reset-lists restores five and
# deliberately leaves auto.list alone, because that one is learned and clearing
# it would throw away what nfqws2 taught itself. The difference is the point, so
# it is pinned here — a name added to one list and forgotten in the other would
# otherwise go unnoticed, and the two live in different files that share no code
# (customize.sh does not source lib/common.sh).
# Two things this has to survive. [^;]* rather than .*: the reset branch ends with
# `; done`, and a greedy .* stops at the `; do` inside it, swallowing the loop
# body. And the newline: the branch is a multi-line block now, so the ctl is
# flattened first — a line-based sed would simply find nothing and the guard would
# report every name as missing.
install_list=$(ls "$REPO_DIR/defaults/lists" 2>/dev/null | sed 's/\.list$//')
reset_list=$(tr '\n' ' ' < "$REPO_DIR/bin/nfqws2-ctl" \
             | sed -n 's/.*reset-lists) *for f in \([^;]*\); do.*/\1/p')

# Exact tokens, not substrings: "ipset" is a prefix of "ipset_exclude".
list_has() { printf '%s\n' "$1" | tr ' ' '\n' | grep -qx "$2"; }
if list_has "$install_list" auto; then _ok "install seeds auto.list"; else _fail "install does not seed auto.list"; fi
if list_has "$reset_list" auto; then _fail "reset-lists touches the learned list"; else _ok "reset-lists leaves auto.list alone"; fi
for n in $install_list; do
  [ "$n" = "auto" ] && continue
  if list_has "$reset_list" "$n"; then _ok "reset-lists restores $n"; else _fail "reset-lists misses $n"; fi
done
for n in $reset_list; do
  if list_has "$install_list" "$n"; then _ok "install seeds $n"; else _fail "install misses $n"; fi
done

# ── lists vs defaults/lists ───────────────────────────────────────────────────
section "lists/ and defaults/lists/ agree"

# These two copies drifted apart once already (commit af8101b): customize.sh
# installs from lists/, while reset-lists restores from defaults/lists/, so a
# stale copy in either place makes "fresh install" and "reset lists" produce
# different results — silently re-adding entries one of them had dropped.
list_lines() { grep -cv -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$1" 2>/dev/null || echo 0; }

for f in "$REPO_DIR"/defaults/lists/*.list; do
  b="${f##*/}"
  if [ ! -f "$REPO_DIR/lists/$b" ]; then
    _fail "lists/$b is missing while defaults/lists/$b exists"
    continue
  fi
  if cmp -s "$f" "$REPO_DIR/lists/$b"; then
    _ok "lists/$b matches defaults/lists/$b"
  else
    _fail "lists/$b differs from defaults/lists/$b ($(list_lines "$REPO_DIR/lists/$b") vs $(list_lines "$f") entries)"
  fi
done

section "lists are sane"

# The CR check that used to sit here is gone: it was the same broken grep as
# above, and the line-endings section already covers every list. What is left is
# the part that is specific to lists — ipset entries are "1.2.3.0/24" style and
# exclude lists may carry comments, so an entry with inner whitespace is the
# thing to catch.
malformed=""
for f in "$REPO_DIR"/lists/*.list; do
  b="${f##*/}"
  bad=$(grep -nE '^[^#]*[[:space:]]+[^[:space:]]' "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*$' | head -1)
  [ -n "$bad" ] && malformed="$malformed lists/$b"
done
assert_eq "" "$(printf '%s' "$malformed" | sed 's/^ *//')" "every list entry is a bare token"

wildcards=$(grep -Hn '^\*\.' "$REPO_DIR"/lists/*.list "$REPO_DIR"/defaults/lists/*.list 2>/dev/null || true)
assert_eq "" "$wildcards" "lists contain zero unsupported wildcard (*) domain patterns"

user_excl_overlap=$(awk 'NR==FNR{e[$0]=1;next} ($0 != "" && !/^#/ && ($0 in e)){print $0}' \
  "$REPO_DIR/lists/exclude.list" "$REPO_DIR/lists/user.list" 2>/dev/null || true)
assert_eq "" "$user_excl_overlap" "user.list and exclude.list do not overlap"

ipset_excl_overlap=$(awk 'NR==FNR{e[$0]=1;next} ($0 != "" && !/^#/ && ($0 in e)){print $0}' \
  "$REPO_DIR/lists/ipset_exclude.list" "$REPO_DIR/lists/ipset.list" 2>/dev/null || true)
assert_eq "" "$ipset_excl_overlap" "ipset.list and ipset_exclude.list do not overlap"

section "strategy catalogs stay clean and resolvable"

cat_bad_fake=$(grep -hv '^[[:space:]]*#' "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null \
  | tr ' \t' '\n\n' | grep -E '^--lua-desync=fake($|:)' | grep -vE ':(blob|fake_blob|pattern)=' || true)
assert_eq "" "$cat_bad_fake" "catalog fake rules always specify a blob or pattern"

cat_missing_blobs=""
cat_blob_refs=$(grep -hoE ':(blob|fake_blob|seqovl_pattern|pattern|fallback)=[A-Za-z0-9_.-]+' "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null \
  | sed 's/.*=//' | sort -u)
for b in $cat_blob_refs; do
  case "$b" in 0x*|fake_default_tls|fake_default_http|fake_default_quic) continue ;; esac
  [ -f "$REPO_DIR/blobs/$b.bin" ] || cat_missing_blobs="$cat_missing_blobs $b"
done
assert_eq "" "$(printf '%s' "$cat_missing_blobs" | sed 's/^ *//')" "every catalog blob reference resolves to blobs/*.bin"

cat_bad_proto=$(grep -hnE -- '(multisplit|multidisorder|fakedsplit|fakeddisorder|hostfakesplit|tls_mod|fake_default_tls)' \
  "$REPO_DIR/strategy-catalogs/udp_quic.list" "$REPO_DIR/strategy-catalogs/udp_voice.list" 2>/dev/null || true)
assert_eq "" "$cat_bad_proto" "UDP catalogs contain no TCP-only desync calls"

cat_dead_syndata=$(grep -hnE -- '--lua-desync=syndata' "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null || true)
assert_eq "" "$cat_dead_syndata" "catalogs contain no in-section dead syndata prefixes"

cat_banned=$(grep -hnE -- '--lua-desync=(http_method_obfuscate|http_version_downgrade|discord_urgent_sni|tlsrec)(:|$| )' "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null || true)
assert_eq "" "$cat_banned" "catalogs contain no removed or broken desync modules"

bad_md5=$(grep -hv '^[[:space:]]*#' "$REPO_DIR"/defaults/*.conf "$REPO_DIR"/strategies/*.conf "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null \
  | tr ' \t"' '\n\n\n' | grep '^--lua-desync=' | grep ':tcp_md5' | grep -v ':tcp_nop_del' || true)
assert_eq "" "$bad_md5" "every :tcp_md5 invocation includes :tcp_nop_del to preserve 40B options budget"

bad_ttl0=$(grep -hnE -- ':(ip_ttl|ip6_ttl)=0(:|$| |")' "$REPO_DIR"/defaults/*.conf "$REPO_DIR"/strategies/*.conf "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null || true)
assert_eq "" "$bad_ttl0" "configs and catalogs contain no invalid ip_ttl=0 or ip6_ttl=0"

bad_pfilter=$(grep -hnE -- '--filter-(tcp|udp)=([^ "\t]*,,|,|[^ "\t]*,(["'\'' \t]|$)|(["'\'' \t]|$))' \
  "$REPO_DIR"/defaults/*.conf "$REPO_DIR"/strategies/*.conf "$REPO_DIR"/strategy-catalogs/*.list 2>/dev/null || true)
assert_eq "" "$bad_pfilter" "configs and catalogs contain no malformed empty or trailing-comma port filters"

bad_synack_wsize=$(awk '
  FNR == 1 || /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=/ { pl = "all" }
  /^[[:space:]]*#/ { next }
  {
    for (i = 1; i <= NF; i++) {
      t = $i; gsub(/["\\'\'']/, "", t)
      if (i == 1) sub(/^[A-Za-z_][A-Za-z0-9_]*=/, "", t)
      if (t == "--new") { pl = "all" }
      else if (t ~ /^--payload=/) { pl = substr(t, 11) }
      else if (t ~ /^--lua-desync=(synack|wsize)(:|$)/) {
        if (pl !~ /(^|,)(all|empty)(,|$)/) print FILENAME ":" FNR ":" t " under --payload=" pl
      }
    }
  }' "$REPO_DIR"/defaults/*.conf "$REPO_DIR"/strategies/*.conf 2>/dev/null || true)
assert_eq "" "$bad_synack_wsize" "synack and wsize only appear under empty or all payload filters"

# ── installer ─────────────────────────────────────────────────────────────────
section "installer covers the shipped binaries"

# binaries/ is built by CI, not committed; the files themselves are checked
# when present, the customize.sh ABI mapping always. customize.sh maps the
# manager-provided $ARCH (Magisk/KernelSU/APatch API), so run its real case
# block against each value instead of grepping for patterns.
abi_case=$(sed -n '/^case "$ARCH" in/,/^esac/p' "$REPO_DIR/customize.sh")
[ -n "$abi_case" ] || abi_case='echo BAD'
for pair in "arm64 android-arm64" "arm android-arm" "x86_64 android-x86_64" "x86 android-x86"; do
  set -- $pair
  got=$(BIN=; ARCH=$1; eval "$abi_case"; printf '%s' "${BIN:-none}")
  assert_eq "$2" "$got" "customize.sh maps ARCH $1 to $2"
done
got=$(BIN=; ARCH=mips; eval "$abi_case" >/dev/null 2>&1; printf '%s' "${BIN:-unset}")
assert_eq "unset" "$got" "customize.sh rejects an unknown ARCH"
for b in android-arm android-arm64 android-x86 android-x86_64; do
  [ -d "$REPO_DIR/binaries" ] && assert_file "$REPO_DIR/binaries/$b/nfqws2" "binaries/$b/nfqws2 exists"
done

section "pkglist is built from inline Java source in CI"

assert_file "$REPO_DIR/java/pkglist/com/deathwatcher/PkgList.java" "PkgList Java source exists"
assert_file "$REPO_DIR/.github/scripts/build-pkglist.sh" "build-pkglist.sh exists"
assert_contains "$(cat "$REPO_DIR/.gitignore")" "bin/pkglist.jar" ".gitignore ignores CI-built bin/pkglist.jar"
assert_contains "$(cat "$REPO_DIR/.gitignore")" "bin/pkglist.dex" ".gitignore ignores bin/pkglist.dex"
assert_contains "$(cat "$REPO_DIR/customize.sh")" '"$MODPATH/java"' "customize.sh deletes java/ source dir on install"
assert_contains "$(cat "$REPO_DIR/bin/nfqws2-ctl" "$REPO_DIR"/lib/ctl/*.sh)" "bin/pkglist.jar" "nfqws2-ctl loads bin/pkglist.jar"
assert_eq "0" "$(cat "$REPO_DIR/bin/nfqws2-ctl" "$REPO_DIR"/lib/ctl/*.sh | grep -c 'pkglist\.dex')" "nfqws2-ctl does not reference legacy pkglist.dex"
assert_eq "0" "$(grep -c 'pkglist\.dex' "$REPO_DIR/.github/scripts/build-pkglist.sh")" "build-pkglist.sh builds pkglist.jar only without pkglist.dex"
assert_eq "0" "$(grep -c 'pkglist\.dex' "$REPO_DIR/.github/workflows/build-pkglist.yml")" "build-pkglist.yml uploads pkglist.jar only"
assert_contains "$(cat "$REPO_DIR/.github/scripts/build-pkglist.sh")" '--lib "$ANDROID_JAR"' "D8 receives the platform library for Java 8 desugaring"
if command -v javac >/dev/null 2>&1; then
  pkg_tmp=$(mktemp -d "${NFQWS_TEST_TMP:-/tmp}/nfqws2-pkglist.XXXXXX")
  javac --release 8 -Xlint:-options -d "$pkg_tmp" "$REPO_DIR"/java/pkglist/com/deathwatcher/*.java \
    "$REPO_DIR/tests/java/com/deathwatcher/DotProbeTest.java"
  assert_rc 0 $? "PkgList and DotProbe compile with javac --release 8"
  keytool -genkeypair -alias server -keyalg EC -storetype PKCS12 -storepass test-only -keypass test-only \
    -keystore "$pkg_tmp/test.p12" -dname CN=resolver.test -ext SAN=dns:resolver.test -validity 1 >/dev/null 2>&1
  assert_rc 0 $? "create ephemeral certificate for the loopback DoT server"
  java -cp "$pkg_tmp" com.deathwatcher.DotProbeTest "$pkg_tmp/test.p12"
  assert_rc 0 $? "DNS framing, certificate verification and loopback DoT replies"
  rm -rf "$pkg_tmp"
else
  _ok "javac not available on host, skipping local PkgList.java compile check (runs in CI)"
fi

section "installer wires up the runtime"

assert_contains "$(cat "$REPO_DIR/customize.sh")" 'cp -f "$MODPATH/binaries/$BIN/nfqws2" "$MODPATH/bin/nfqws2"' \
  "customize.sh installs the picked binary as bin/nfqws2"
for f in user exclude ipset ipset_exclude auto probe_hosts; do
  assert_contains "$(cat "$REPO_DIR/customize.sh")" "$f" "customize.sh seeds $f.list"
done

for libf in "$REPO_DIR"/lib/*.sh; do
  assert_contains "$(cat "$REPO_DIR/customize.sh")" "lib/${libf##*/}" \
    "customize.sh explicitly requires lib/${libf##*/}"
done
for ctlf in "$REPO_DIR"/lib/ctl/*.sh; do
  assert_contains "$(cat "$REPO_DIR/customize.sh")" "lib/ctl/${ctlf##*/}" \
    "customize.sh explicitly requires lib/ctl/${ctlf##*/}"
done

# Magisk / KernelSU / APatch execute customize.sh with PWD outside $MODPATH (for
# example / or a tmpfs dir), so any unquoted relative glob such as lib/*.sh stays
# unexpanded and fails the install. Exercise the real required-file loop from an
# empty CWD to verify every check anchors against $MODPATH.
req_loop=$(sed -n '/^for f in \\$/,/^done$/p' "$REPO_DIR/customize.sh")
assert_contains "$req_loop" '"$MODPATH/$f"' "customize.sh file loop resolves paths under MODPATH"
cust_box=$(mktemp -d "${NFQWS_TEST_TMP:-/tmp}/nfqws2-cust.XXXXXX")
cust_cwd="$cust_box/cwd"
cust_mod="$cust_box/mod"
mkdir -p "$cust_cwd" "$cust_mod/lib" "$cust_mod/bin" "$cust_mod/system/bin" "$cust_mod/defaults" "$cust_mod/binaries/android-arm64"
for s in service.sh action.sh post-fs-data.sh boot-completed.sh uninstall.sh \
  bin/nfqws2-ctl system/bin/nfqws2-ctl defaults/nfqws2.conf; do
  cp "$REPO_DIR/$s" "$cust_mod/$s"
done
cp -R "$REPO_DIR"/lib/. "$cust_mod/lib/"
printf '#!/system/bin/sh\n' > "$cust_mod/binaries/android-arm64/nfqws2"
cust_ok=$(cd "$cust_cwd" && MODPATH="$cust_mod" BIN="android-arm64" eval "abort() { echo \"\$1\"; exit 1; }; $req_loop" 2>&1)
assert_rc 0 $? "customize.sh file verification passes from unrelated CWD ($cust_ok)"
rm -f "$cust_mod/lib/bench.sh"
cust_miss=$(cd "$cust_cwd" && MODPATH="$cust_mod" BIN="android-arm64" eval "abort() { echo \"\$1\"; exit 1; }; $req_loop" 2>&1)
assert_rc 1 $? "missing lib file fails customize.sh verification explicitly"
assert_contains "$cust_miss" "lib/bench.sh" "missing lib file reports the exact missing filename"
rm -rf "$cust_box"

# These two steps fail loudly instead of letting the install report success on a
# device where /data/adb is not writable. The rest of the installer is
# self-healing — load_conf recreates a missing config and the lists — but nothing
# recreates a directory it cannot write to.
assert_contains "$(cat "$REPO_DIR/customize.sh")" \
  'mkdir -p "$CONF/lists" "$CONF/state" "$CONF/logs" "$CONF/imports" "$CONF/strategies"' \
  "customize.sh creates the config tree"
# Flattened first: the continuation sits on the next line, and grep matches within
# a line. Same trap as the reset-lists guard above.
installer_flat=$(tr '\n' ' ' < "$REPO_DIR/customize.sh" | tr -s ' ')
assert_match "$installer_flat" \
  'mkdir -p "\$CONF/lists".*\|\| abort' \
  "and aborts when the config tree cannot be created"
# `.*` rather than a literal separator: flattening the file leaves the backslash of
# the line continuation in place, so the two are not adjacent.
assert_match "$installer_flat" \
  'cp -f "\$MODPATH/defaults/nfqws2.conf" "\$CONF/nfqws2.conf".*\|\| abort' \
  "and aborts when the config cannot be written"

section "service entry points the WebUI relies on"

for cmd in start autostart stop restart reload status firewall_apply firewall_stop ensure_watchdog; do
  assert_contains "$(cat "$REPO_DIR/service.sh")" "$cmd)" "service.sh handles $cmd"
done

section "upstreams metadata"

UPSTREAMS="$REPO_DIR/upstreams.json"
assert_file "$UPSTREAMS" "upstreams.json exists"
# Match each reviewed revision to its project. A SHA elsewhere in the file
# must not satisfy this check, and a truncated or overlong hash is invalid.
while read -r proj ref; do
  actual=$(awk -F '"' -v id="$proj" '$2=="id" {current=$4} $2=="ref" && current==id {print $4}' "$UPSTREAMS")
  assert_eq "$ref" "$actual" "upstreams.json records the reviewed revision of $proj"
  case "$ref" in
    v*) ;;
    *) assert_match "$actual" '^[0-9a-f]{40}$' "$proj uses a full commit SHA" ;;
  esac
  if [ "$proj" = zapret2 ]; then
    assert_contains "$(cat "$REPO_DIR/.github/scripts/build-android-binaries.sh")" \
      'ZAPRET2_SHA="${ZAPRET2_SHA:-'"$actual"'}"' \
      "Android build pins the reviewed zapret2 commit"
  fi
done <<'UPSTREAM_REFS'
zapret2 15b9209bfd690097fa3f59462c76b10ebea3b243
ext 4bdf1a7cf2424acf3125984243264697078355bd
nfqws-menu 079f48df29baac092063b76045b733db5a97df0e
flowseal 25e5ea9d7ac0938bbfbce8e13537cb15f14d227e
zapret2-next 0b36eeb564cf99418dd9d3f673e89c91ca225369
zapret-manager 6dfe9175d7df79c9a71d6b1b3477577e6c4a14d2
nfqws2-keenetic v1.6.2
tachyon bfe9e35519de629ccf1f938e557a14809da5b5c2
bindhosts v2.1.5
nfqws2-keenetic-selector 2b51786fb0cb0aa1b28f9dc70b02c671e619cf3b
nfqws-menu-openwrt c3f622cf26b0b5cc178fe9b1f5b3114550f16dd0
netzapret 420ff2ecbacd8ad5706e207d5aea09e7bfe8b7d1
dpi-detector 1f7a2c1c1555c6347fb4535a5425a9a5c463382d
UPSTREAM_REFS
section "Android native build patches"
native_build=$(cat "$REPO_DIR/.github/scripts/build-android-binaries.sh")
for patch_name in 001-tls-reasm-fastpath.patch 002-applist-parentheses.patch 003-android-clang.patch; do
  assert_file "$REPO_DIR/.github/patches/$patch_name" "$patch_name is shipped with the builder"
  assert_contains "$native_build" "$patch_name" "Android build applies $patch_name"
done
for warning in logical-op-parentheses bitwise-op-parentheses address-of-packed-member; do
  assert_contains "$native_build" "-Werror=$warning" "Android build rejects $warning regressions"
done
assert_file "$REPO_DIR/.github/patches/libnfnetlink-android.patch" "Android socklen_t patch is present"
assert_file "$REPO_DIR/tests/native/test_checksum.c" "native IPv6 checksum test is present"
assert_contains "$native_build" 'tests/native/test_checksum.c' "Android build checks IPv6 checksums"
applist_fix=$(grep '^+[^+]' "$REPO_DIR/.github/patches/002-applist-parentheses.patch")
assert_contains "$applist_fix" '(l3proto != IPPROTO_IP && l3proto != IPPROTO_IPV6) ||' "app lookup groups network protocols"
assert_contains "$applist_fix" '(l4proto != IPPROTO_TCP && l4proto != IPPROTO_UDP)' "app lookup groups transport protocols"
assert_contains "$applist_fix" '&& !match->process_name) ||' "app filter groups the missing process check"
assert_contains "$applist_fix" '(dp->filter_app_status==APP_UNKNOWN && match->process_name)' "app filter groups the unexpected process check"

section "upstream Lua helpers"
assert_contains "$(cat "$REPO_DIR/lua/wssize-compensate.lua")" "dis.frag_off" "wssize-compensate checks dis.frag_off for zapret2 v1.0.8"
assert_contains "$(cat "$REPO_DIR/lua/quic-upgrade.lua")" "header_end >= 1200" "quic-upgrade bounds padding length safely"
assert_contains "$(cat "$REPO_DIR/lua/zapret-antidpi.lua")" "function wssize_fixer" "zapret-antidpi provides upstream wssize_fixer"
_ws_fixer_block="$(sed -n '/^function wssize_fixer(/,/^end$/p' "$REPO_DIR/lua/zapret-antidpi.lua")"
_ws_delta_line="$(printf '%s\n' "$_ws_fixer_block" | grep -n "st.scale_delta" | head -n 1 | cut -d: -f1)"
_ws_cutoff_line="$(printf '%s\n' "$_ws_fixer_block" | grep -n "precompose parsed cutoff range" | head -n 1 | cut -d: -f1)"
_ws_rewrite_line="$(printf '%s\n' "$_ws_fixer_block" | grep -n "wsize_rewrite(" | head -n 1 | cut -d: -f1)"
if [ -n "$_ws_delta_line" ] && [ -n "$_ws_cutoff_line" ] && [ -n "$_ws_rewrite_line" ] && [ "$_ws_cutoff_line" -gt "$_ws_delta_line" ] && [ "$_ws_rewrite_line" -gt "$_ws_cutoff_line" ]; then
  _ok "wssize_fixer defers cutoff parsing into non-cutoff branch before wsize_rewrite"
else
  _fail "wssize_fixer defers cutoff parsing into non-cutoff branch before wsize_rewrite -- delta=$_ws_delta_line cutoff=$_ws_cutoff_line rewrite=$_ws_rewrite_line"
fi
# The fixer state used to live in flat lua_state.wssize_fixer_* fields, which
# every instance of the function shared: two wssize_fixer desyncs on one
# connection overwrote each other's cutoff. Upstream moved it into a table keyed
# by func_instance.
assert_contains "$_ws_fixer_block" "wssize_fixer[desync.func_instance]" "wssize_fixer keys its state by instance"
assert_contains "$_ws_fixer_block" "th_win>0" "wssize_fixer skips zero-window packets (zapret2 8f0fbb0bf)"
assert_contains "$(cat "$REPO_DIR/lua/zapret-auto.lua")" "dpi_redirect = false" "zapret-auto resets dpi_redirect field cleanly (zapret2 de172f0c4)"
assert_contains "$(cat "$REPO_DIR/lua/zapret-lib.lua")" "function pos_parse" "zapret-lib provides upstream pos_parse"
assert_contains "$(cat "$REPO_DIR/strategies/universal_v13.conf")" "quic_upgrade" "universal_v13 pairs quic_upgrade after fake in QUIC profile"
assert_contains "$(cat "$REPO_DIR/defaults/nfqws2.conf")" "--lua-desync=multisplit:pos=1,midsld" "defaults/nfqws2.conf preserves pos=1 split (nfqws-menu PR #47)"
assert_contains "$(cat "$REPO_DIR/strategies/MartinBacker.conf")" "--lua-desync=multisplit:pos=1,midsld" "MartinBacker preserves pos=1 split (nfqws-menu PR #47)"
assert_contains "$(cat "$REPO_DIR/lists/ipset.list")" "3.127.64.0/20" "lists/ipset.list carries netzapret Roblox subnet 3.127.64.0/20"
assert_contains "$(cat "$REPO_DIR/lists/ipset.list")" "18.196.208.0/20" "lists/ipset.list carries netzapret Roblox subnet 18.196.208.0/20"
assert_contains "$(cat "$REPO_DIR/lists/ipset.list")" "52.28.208.0/20" "lists/ipset.list carries netzapret Roblox subnet 52.28.208.0/20"
assert_contains "$(cat "$REPO_DIR/defaults/lists/ipset.list")" "18.196.208.0/20" "defaults/lists/ipset.list carries netzapret Roblox subnet 18.196.208.0/20"
assert_contains "$(cat "$REPO_DIR/defaults/lists/ipset.list")" "52.28.208.0/20" "defaults/lists/ipset.list carries netzapret Roblox subnet 52.28.208.0/20"
assert_contains "$(cat "$REPO_DIR/defaults/lists/exclude.list")" "xmeye.org" "defaults/lists/exclude.list includes XMeye P2P excludes"
assert_contains "$(cat "$REPO_DIR/lists/exclude.list")" "xmeye.org" "lists/exclude.list includes XMeye P2P excludes"
assert_contains "$(cat "$REPO_DIR/defaults/lists/exclude.list")" "xiaozhi.me" "defaults/lists/exclude.list includes xiaozhi.me exclude (Zapret-Manager v5.115)"
assert_contains "$(cat "$REPO_DIR/lists/exclude.list")" "xiaozhi.me" "lists/exclude.list includes xiaozhi.me exclude (Zapret-Manager v5.115)"

# Substring expansion is a bash/ksh extension. On Android `sh` is mksh, which has
# it, but dash — `sh` on Ubuntu and therefore in CI — answers "Bad substitution",
# and the failure only shows up at runtime in the one branch that uses it. That is
# how a `${pad:0:n}` in the TCP16 volume probe passed every local run and broke
# the release: the suite ran under bash here and under dash there.
_substr_hits=$(grep -rnE '\$\{[A-Za-z_][A-Za-z_0-9]*:([0-9]|\$)' \
  "$REPO_DIR/lib" "$REPO_DIR/bin/nfqws2-ctl" "$REPO_DIR"/system/bin/* \
  "$REPO_DIR/service.sh" "$REPO_DIR/action.sh" "$REPO_DIR/post-fs-data.sh" \
  "$REPO_DIR/boot-completed.sh" "$REPO_DIR/customize.sh" "$REPO_DIR/uninstall.sh" 2>/dev/null |
  awk -F: '$3 !~ /^[[:space:]]*#/')
if [ -z "$_substr_hits" ]; then
  _ok "no non-POSIX substring expansion (\${var:0:n}) in the module's shell code"
else
  _fail "non-POSIX substring expansion breaks dash -- $_substr_hits"
fi

section "vt_soft_crck_v6 strategy invariants"
VT_CONF="$REPO_DIR/strategies/vt_soft_crck_v6.conf"
assert_file "$VT_CONF" "vt_soft_crck_v6 strategy config exists"
assert_contains "$(cat "$VT_CONF")" "tcp_ts=-10000" "vt_soft_crck_v6 uses soft tcp_ts=-10000"
assert_not_contains "$(grep -v '^[[:space:]]*#' "$VT_CONF")" "tcp_ts_up" "vt_soft_crck_v6 omits aggressive tcp_ts_up"
assert_contains "$(cat "$VT_CONF")" "zero_256.bin" "vt_soft_crck_v6 uses zero fake blob for video profile"
assert_contains "$(cat "$REPO_DIR/strategies/meta.tsv")" "vt_soft_crck_v6	JagKubarev	JagKubarev/vpn-tethering-ultra" "meta.tsv attributes vt_soft_crck_v6"

section "13-repo audit: syndata google video exclusions, google.list hygiene, soft_web & lists"
for sc in alt5 syndata; do
  sc_txt=$(cat "$REPO_DIR/strategies/$sc.conf")
  assert_contains "$sc_txt" "--ipset-exclude-ip=74.125.0.0/16,173.194.0.0/16" "$sc excludes Google Video subnets from main syndata profile"
  assert_contains "$sc_txt" "--hostlist-exclude-domains=googlevideo.com" "$sc excludes googlevideo domains from main syndata profile"
done
alt5_google=$(awk '/--hostlist=\$LISTS_DIR\/google\.list/,/NFQWS_USER|IPV6_ENABLED/' "$REPO_DIR/strategies/alt5.conf")
assert_not_contains "$alt5_google" "syndata" "alt5 google.list profile no longer runs syndata"
assert_not_contains "$(cat "$REPO_DIR/lists/google.list")" "discordapp" "lists/google.list does not contain Discord CDN hosts (BH-010)"
assert_file "$REPO_DIR/strategies/soft_web.conf" "soft_web lightweight strategy exists"
assert_contains "$(cat "$REPO_DIR/strategies/soft_web.conf")" "tls_clienthello_www_sferum_ru.bin" "soft_web uses tls_clienthello_www_sferum_ru fake"
assert_contains "$(cat "$REPO_DIR/strategies/soft_web.conf")" "repeats=4" "soft_web lowers QUIC/TLS repeats to 4"
assert_contains "$(cat "$REPO_DIR/strategies/meta.tsv")" "soft_web	chepi228	chepi228/zapret-rust" "meta.tsv attributes soft_web"
assert_contains "$(cat "$REPO_DIR/lists/geoblock.list")" "mistral.ai" "geoblock.list includes mistral.ai"
assert_contains "$(cat "$REPO_DIR/lists/geoblock.list")" "serif.com" "geoblock.list includes Affinity/Serif domain"
assert_contains "$(cat "$REPO_DIR/lists/user.list")" "canva-static.com" "user.list includes full Canva domains"

section "4-target audit: verified blobs, max_ru SNI fix & community fakemultisplit Lua"
for nb in tls_clienthello_web_max_ru.bin tls_clienthello_alfabank_ru.bin tls_clienthello_hcaptcha_com.bin \
          tls_clienthello_rutracker_org_kyber.bin tls_clienthello_2gis_ru.bin tls_clienthello_chat_wb_ru.bin \
          tls_clienthello_storage_yandexcloud_net.bin fake_http_ovhcloud.bin tls_clienthello_chat_deepseek_com.bin \
          tls_clienthello_vk_com_kyber.bin tls_clienthello_sberbank_ru_v2.bin http_iana_org.bin \
          dtls_clienthello_w3_org.bin syn_packet.bin; do
  assert_file "$REPO_DIR/blobs/$nb" "new verified blob $nb exists in blobs/"
done
for nl in fakemultisplit.lua fakemultidisorder.lua tls-rnd.lua; do
  assert_file "$REPO_DIR/lua/$nl" "community Lua module $nl exists in lua/"
done
assert_contains "$(cat "$REPO_DIR/lua/fakemultisplit.lua")" "function fakemultisplit(" "fakemultisplit defines entrypoint"
assert_contains "$(cat "$REPO_DIR/lua/fakemultidisorder.lua")" "function fakemultidisorder(" "fakemultidisorder defines entrypoint"
for fc in vt_soft_crck_v6 z2r_rocket tr_turk_telekom MartinBacker rostelecom z_attacker; do
  assert_not_contains "$(cat "$REPO_DIR/strategies/$fc.conf")" "tls_clienthello_max_ru.bin" "$fc no longer sends www.onetrust.com (max_ru)"
  assert_contains "$(cat "$REPO_DIR/strategies/$fc.conf")" "tls_clienthello_web_max_ru.bin" "$fc uses genuine tls_clienthello_web_max_ru.bin"
done
assert_contains "$(grep -A2 -- '--payload=http_req' "$REPO_DIR/strategies/vt_soft_crck_v6.conf")" "http_iana" "vt_soft_crck_v6 uses HTTP blob for http_req payload"
assert_contains "$(grep -A2 -- '--payload=http_req' "$REPO_DIR/strategies/tr_turk_telekom.conf")" "http_iana" "tr_turk_telekom uses HTTP blob for http_req payload"

harness_finish
