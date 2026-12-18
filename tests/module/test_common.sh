#!/bin/sh
# Unit tests for the pure logic in the shell library (lib/*.sh).
# Everything here runs without touching a device: no iptables, no /data/adb.

HERE=$(cd "$(dirname "$0")" && pwd)
TESTS_DIR=$(cd "$HERE/.." && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
. "$TESTS_DIR/lib/harness.sh"

sandbox_init
trap sandbox_cleanup INT TERM
load_common
conf_reset
load_conf

# ── norm_args ─────────────────────────────────────────────────────────────────
section "norm_args: comment stripping and whitespace"

out=$(norm_args '--foo   --bar
   # this is a comment
   --baz')
assert_eq "--foo --bar --baz" "$out" "drops comment lines and collapses whitespace"

out=$(norm_args 'a\\b')
assert_eq "ab" "$out" "strips backslashes"

out=$(norm_args '   leading and trailing   ')
assert_eq "leading and trailing" "$out" "trims the edges"

section "norm_args: path rewriting"

out=$(norm_args '--lua-init=@/opt/etc/nfqws2/lua/zapret-lib.lua')
assert_eq "--lua-init=@$LUA_DIR/zapret-lib.lua" "$out" "lua path -> \$LUA_DIR"

out=$(norm_args '--blob=x:/opt/etc/nfqws2/blobs/stun.bin')
assert_eq "--blob=x:$BLOBS_DIR/stun.bin" "$out" "blobs path -> \$BLOBS_DIR"

out=$(norm_args '--hostlist=/opt/etc/nfqws2/lists/user.list')
assert_eq "--hostlist=$LISTS_DIR/user.list" "$out" "lists path -> \$LISTS_DIR"

out=$(norm_args '--debug=@/opt/var/log/nfqws2.log')
assert_eq "--debug=@$LOG_DIR/nfqws2.log" "$out" "log path -> \$LOG_DIR"

# The generic /opt/etc/nfqws2 rule must not swallow the specific ones above.
out=$(norm_args '/opt/etc/nfqws2/lua/a.lua /opt/etc/nfqws2/lists/b.list /opt/etc/nfqws2/c.conf')
assert_eq "$LUA_DIR/a.lua $LISTS_DIR/b.list $CONFDIR/c.conf" "$out" \
  "specific paths win over the generic /opt/etc/nfqws2 rule"

out=$(norm_args '--lua-init=@/opt/zapret2/lua/zapret-lib.lua')
assert_eq "--lua-init=@$LUA_DIR/zapret-lib.lua" "$out" "modern zapret2 lua path -> \$LUA_DIR"

out=$(norm_args '--blob=x:/opt/zapret2/files/fake/tls.bin')
assert_eq "--blob=x:$BLOBS_DIR/tls.bin" "$out" "modern zapret2 files/fake path -> \$BLOBS_DIR"

out=$(norm_args '--blob=x:/opt/zapret2/blobs/stun.bin')
assert_eq "--blob=x:$BLOBS_DIR/stun.bin" "$out" "modern zapret2 blobs path -> \$BLOBS_DIR"

out=$(norm_args '--hostlist=/opt/zapret2/lists/user.list')
assert_eq "--hostlist=$LISTS_DIR/user.list" "$out" "modern zapret2 lists path -> \$LISTS_DIR"

out=$(norm_args '--debug=@/opt/var/log/zapret2.log')
assert_eq "--debug=@$LOG_DIR/nfqws2.log" "$out" "modern zapret2 log path -> \$LOG_DIR/nfqws2.log"

out=$(norm_args '/opt/zapret2/lua/a.lua /opt/zapret2/files/fake/b.bin /opt/zapret2/config')
assert_eq "$LUA_DIR/a.lua $BLOBS_DIR/b.bin $CONFDIR/config" "$out" \
  "specific paths win over the generic /opt/zapret2 rule"

# ── list_count ────────────────────────────────────────────────────────────────
section "list_count"

printf 'a.com\n\n# comment\n  \nb.com\n' > "$LISTS_DIR/user.list"
assert_eq "2" "$(list_count "$LISTS_DIR/user.list")" "counts only real entries"

assert_eq "0" "$(list_count "$LISTS_DIR/does-not-exist.list")" "missing file counts as 0"

: > "$LISTS_DIR/user.list"
assert_eq "0" "$(list_count "$LISTS_DIR/user.list")" "empty file counts as 0"

section "list_counts agrees with list_count"

# json-status counts all its lists with one grep; the numbers must stay exactly
# what list_count gives file by file, including for missing and edge-case files.
printf 'a.com\r\n\r\n# c\r\nb.com' > "$LISTS_DIR/user.list"
printf 'x\n\t\n  # y\nz\n' > "$LISTS_DIR/exclude.list"
printf 'one\n' > "$LISTS_DIR/user.list.bak"
: > "$LISTS_DIR/auto.list"
mkdir -p "$LISTS_DIR/dir.list"
set --
want=""
for f in user exclude auto user.list.bak dir does-not-exist user; do
  case "$f" in *.bak) p="$LISTS_DIR/$f" ;; *) p="$LISTS_DIR/$f.list" ;; esac
  set -- "$@" "$p"
  want="$want${want:+ }$(list_count "$p")"
done
assert_eq "$want" "$(list_counts "$@")" "one number per file, in argument order"
assert_eq "2" "$(list_counts "$LISTS_DIR/exclude.list")" "a single file works too"
rmdir "$LISTS_DIR/dir.list"; rm -f "$LISTS_DIR/user.list.bak"
set --

section "current_mode"

cp "$CONFFILE" "$CONFFILE.keep"
printf 'A=1\nNFQWS_EXTRA_ARGS="$MODE_LIST"\nNFQWS_EXTRA_ARGS="$MODE_ALL"\n' > "$CONFFILE"
assert_eq "list" "$(current_mode)" "the first NFQWS_EXTRA_ARGS line wins"
printf 'NFQWS_EXTRA_ARGS="--x"\n' > "$CONFFILE"
assert_eq "" "$(current_mode)" "no mode, no output"
mv -f "$CONFFILE.keep" "$CONFFILE"

# ── port_list_without ─────────────────────────────────────────────────────────
section "port_list_without"

assert_eq "80,1984" "$(port_list_without '80,443,1984' 443)" "removes a middle port"
assert_eq "443,1984" "$(port_list_without '80,443,1984' 80)" "removes the first port"
assert_eq "80,443" "$(port_list_without '80,443,1984' 1984)" "removes the last port"
assert_eq "80,443" "$(port_list_without '80,443' 5222)" "unknown port changes nothing"
assert_eq "80" "$(port_list_without '80,443' 443)" "single port can disappear"

# ── validate_conf ─────────────────────────────────────────────────────────────
section "validate_conf"

printf 'A=1\nB="x"\n' > "$CONFFILE"
validate_conf "$CONFFILE"; assert_rc 0 $? "plain config passes"

printf 'A=1\nB=`id`\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "backtick is rejected"

printf 'A=1\nB=$(id)\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "command substitution is rejected"

out=$(validate_conf "$CONFFILE" 2>&1)
assert_contains "$out" "line 2" "the offending line number is reported"

printf 'A=1 # trailing comment\nB="x;y|z&w<v>"\n' > "$CONFFILE"
validate_conf "$CONFFILE"; assert_rc 0 $? "comments and quoted metacharacters pass"

printf 'A=1\nB="line one\nline two"\n' > "$CONFFILE"
validate_conf "$CONFFILE"; assert_rc 0 $? "a quoted value may span lines"

printf 'A=1\nB=;id\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "a command in an unquoted value is rejected"

printf 'A=1\nid\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "a bare command line is rejected"

printf 'A=1\nPATH=/tmp\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "assigning PATH is rejected"

printf 'A=1\nB="unterminated\n' > "$CONFFILE"
validate_conf "$CONFFILE" >/dev/null 2>&1; assert_rc 1 $? "an unterminated quote is rejected"

# ── dry_run_check and validate_conf_file ──────────────────────────────────────
section "dry_run_check and validate_conf_file"

conf_reset
validate_conf_file "$CONFFILE"
assert_rc 0 $? "valid conf file passes validate_conf_file"

printf 'NFQWS_BASE_ARGS="--new"\n' > "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "config with --new in base args is rejected by validate_conf_file"

# A conf may come from a restored backup or an imported file; nfqws2 runs as
# root, so it must not load Lua (or write logs/pids) outside the module.
conf_reset
printf 'NFQWS_ARGS="--lua-init=@/sdcard/evil.lua"\n' >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "a lua-init path outside the module is rejected"

conf_reset
printf 'NFQWS_ARGS="--lua-init=@%s/evil.lua"\n' "$SANDBOX" >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "a lua-init path next to the module is rejected"

conf_reset
printf 'NFQWS_ARGS="--debug=@/data/local/tmp/nfqws.log"\n' >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "a debug log outside the module is rejected"

# A restored archive can write CONFDIR lists, so a list file must never be
# loadable as Lua (it would be a config-driven root code execution path).
conf_reset
printf 'NFQWS_ARGS="--lua-init=@%s/lists/user.list"\n' "$CONFDIR" >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "a lua-init pointing at a config directory list is rejected"

conf_reset
printf 'NFQWS_ARGS="--debug=@%s/nfqws2.log"\n' "$LOG_DIR" >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 0 $? "a debug log inside the log directory is accepted"

conf_reset
printf 'NFQWS_ARGS="--pidfile=%s/x.pid"\n' "$STATE_DIR" >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 0 $? "a pidfile inside the state directory is accepted"

conf_reset
printf 'NFQWS_ARGS="--pidfile=/data/local/tmp/x.pid"\n' >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "a pidfile outside the state directory is rejected"

conf_reset
printf 'NFQWS_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua"\n' >> "$CONFFILE"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 0 $? "a lua-init path inside the module is accepted"

conf_reset
MOCK_NFQWS_DRY_RUN_FAIL=1
export MOCK_NFQWS_DRY_RUN_FAIL
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "validate_conf_file fails when nfqws2 dry-run rejects parameters"
unset MOCK_NFQWS_DRY_RUN_FAIL

# ── import_safe_name ──────────────────────────────────────────────────────────
section "import_safe_name"

assert_eq "keenetic" "$(import_safe_name 'keenetic')" "plain name survives"
assert_eq "etcpasswd" "$(import_safe_name '/etc/passwd')" "slashes are stripped"
assert_eq "мой конфиг" "$(import_safe_name 'мой конфиг')" "cyrillic survives, only edges are trimmed"
assert_eq "ab" "$(import_safe_name '..ab')" "leading dots are trimmed"

q="'"
raw="a/b\\c\`d\$e\"f${q}g"
assert_eq "abcdefg" "$(import_safe_name "$raw")" "shell metacharacters are removed"

long=$(printf 'x%.0s' $(seq 1 400))
assert_eq "200" "$(printf '%s' "$(import_safe_name "$long")" | wc -c | tr -d ' ')" "name is capped at 200 chars"

# ── is_keenetic_config ────────────────────────────────────────────────────────
section "is_keenetic_config"

printf 'NFQWS_ARGS="x"\n' > "$SANDBOX/one.conf"
is_keenetic_config "$SANDBOX/one.conf"; assert_rc 1 $? "a single key is not enough"

printf 'NFQWS_ARGS="x"\nISP_INTERFACE="eth0"\n' > "$SANDBOX/two.conf"
is_keenetic_config "$SANDBOX/two.conf"; assert_rc 0 $? "two keys are accepted"

printf '# just a comment\nfoo=bar\n' > "$SANDBOX/none.conf"
is_keenetic_config "$SANDBOX/none.conf"; assert_rc 1 $? "unrelated file is rejected"

# ── is_running ────────────────────────────────────────────────────────────────
section "is_running"

rm -f "$PIDFILE"
is_running; assert_rc 1 $? "no pidfile means not running"

echo "" > "$PIDFILE"
is_running; assert_rc 1 $? "empty pidfile means not running"

echo "0" > "$PIDFILE"
is_running; assert_rc 1 $? "pid 0 is rejected"

echo "notapid" > "$PIDFILE"
is_running; assert_rc 1 $? "non-numeric pid is rejected"

echo "999999" > "$PIDFILE"
is_running; assert_rc 1 $? "dead pid is rejected"

echo "$$" > "$PIDFILE"
# a live process that is not our binary — a recycled PID or another module's
# copy of nfqws2 — must not read as our service, or the start is blocked forever
is_running; assert_rc 1 $? "a live foreign pid is rejected"

cat > "$SANDBOX/fake-nfqws2" <<'X'
#!/bin/sh
sleep 60
X
chmod 0755 "$SANDBOX/fake-nfqws2"
sh "$SANDBOX/fake-nfqws2" &
ours=$!
printf '%s\n' "$ours" > "$PIDFILE"
saved_bin="$NFQWS_BIN"
NFQWS_BIN="$SANDBOX/fake-nfqws2"
is_running; assert_rc 0 $? "our own process (as a script) is accepted"
NFQWS_BIN="$saved_bin"
kill "$ours" 2>/dev/null
rm -f "$PIDFILE"

# ── app_uid_count ─────────────────────────────────────────────────────────────
section "app_uid_count"

rm -f "$APP_UIDS_FILE"
assert_eq "0" "$(app_uid_count)" "missing uid file counts as 0"

printf '10123,10188,10201\n' > "$APP_UIDS_FILE"
assert_eq "3" "$(app_uid_count)" "counts comma-separated uids"

printf '10123,,abc,10201\n' > "$APP_UIDS_FILE"
assert_eq "2" "$(app_uid_count)" "ignores empty and non-numeric fields"

# ── resolve_app_uids ──────────────────────────────────────────────────────────
section "resolve_app_uids"

printf '# packages\ncom.example.browser\ncom.termux\nmissing.app\n' > "$CONFDIR/apps.list"
out=$(resolve_app_uids)
assert_eq "10123,10201" "$out" "resolves only packages present on the device, sorted"

printf 'com.termux\n' > "$CONFDIR/apps.list"
assert_eq "10201" "$(resolve_app_uids)" "single package resolves"

: > "$CONFDIR/apps.list"
assert_eq "" "$(resolve_app_uids)" "empty apps.list resolves to nothing"

# Multi-user / Shelter profile support
export MOCK_USERS="0 10"
printf 'com.termux\n' > "$CONFDIR/apps.list"
assert_eq "10201,1010201" "$(resolve_app_uids)" "unprefixed package resolves across all active profiles"

printf '10:com.termux\n' > "$CONFDIR/apps.list"
assert_eq "1010201" "$(resolve_app_uids)" "prefixed package (10:pkg) resolves only for user 10 (Shelter)"

printf '0:com.termux\n' > "$CONFDIR/apps.list"
assert_eq "10201" "$(resolve_app_uids)" "prefixed package (0:pkg) resolves only for user 0"

printf '10:com.termux\ncom.example.browser\n' > "$CONFDIR/apps.list"
assert_eq "10123,1010123,1010201" "$(resolve_app_uids)" "mix of global and profile-specific packages resolves correctly"
unset MOCK_USERS

# ── _startup_args ─────────────────────────────────────────────────────────────
section "_startup_args"

conf_reset
printf 'ipset.example.com\n' > "$LISTS_DIR/ipset.list"
reload_conf
args=$(_startup_args)
assert_contains "$args" "--user=root" "passes the configured user"
assert_contains "$args" "--qnum=300" "passes the queue number"
assert_contains "$args" "--debug=@$NFQWS_LOG" "LOG_LEVEL=0 logs to nfqws2.log"
assert_not_contains "$args" "--bind-fix4" "no bind-fix without ISP_INTERFACE"
assert_contains "$args" "--ipset=$LISTS_DIR/ipset.list" "ipset block appears when ipset.list is populated"
assert_contains "$args" "--hostlist-exclude=$LISTS_DIR/exclude.list --ipset-ip=0.0.0.0" "ipset block carries exclude.list exclusion"

: > "$LISTS_DIR/ipset.list"
reload_conf
args=$(_startup_args)
assert_not_contains "$args" "--ipset=$LISTS_DIR/ipset.list" "ipset block disappears when ipset.list is empty"
assert_not_contains "$args" "--ipset-ip=0.0.0.0" "ipset-ip marker disappears when ipset.list is empty"

printf 'BLOCK_QUIC=1\n' >> "$CONFFILE"
reload_conf
args=$(_startup_args)
assert_not_contains "$args" "--filter-udp=443" "QUIC block drops the quic desync"

conf_reset
printf 'LOG_LEVEL=1\n' >> "$CONFFILE"
reload_conf
args=$(_startup_args)
assert_contains "$args" "--debug=@$LOG_DIR/nfqws2-debug.log" "LOG_LEVEL=1 logs to the debug file"

conf_reset
printf 'ISP_INTERFACE="wlan0 rmnet0"\n' >> "$CONFFILE"
reload_conf
args=$(_startup_args)
assert_contains "$args" "--bind-fix4" "multiple ISP interfaces enable bind-fix4"
assert_contains "$args" "--bind-fix6" "bind-fix6 follows when IPv6 is on"

conf_reset
printf 'ISP_INTERFACE="wlan0 rmnet0"\nIPV6_ENABLED=0\n' >> "$CONFFILE"
reload_conf
args=$(_startup_args)
assert_contains "$args" "--bind-fix4" "bind-fix4 still applies"
assert_not_contains "$args" "--bind-fix6" "bind-fix6 is skipped with IPv6 disabled"

section "_startup_args: call bypass"
conf_reset
reload_conf
args=$(_startup_args)
assert_not_contains "$args" "calls_stun" "off by default"
printf 'CALLS_BYPASS=1\n' >> "$CONFFILE"
reload_conf
args=$(_startup_args)
assert_contains "$args" "--blob=calls_stun:@$BLOBS_DIR/stun.bin" "on: the STUN blob is loaded"
assert_contains "$args" "--filter-udp=590-1400,3478-3482 --filter-l7=stun" "STUN on call ports is faked"
assert_contains "$args" "157.240.0.0/16" "the Meta networks are filled in"
assert_contains "$args" "149.154.160.0/20" "and the Telegram ones"
assert_contains "$args" "2001:67c:4e8::/48" "IPv6 included"
assert_not_contains "$args" "@META@" "no placeholder is left"
assert_contains "$args" "--hostlist-domains=whatsapp.net" "the WhatsApp TLS channel has its profile"
assert_not_contains "$args" "#" "without the comments of its file"
pre=${args%%--filter-udp=590-1400*}
assert_not_contains "$pre" "--new" "before every strategy profile"

section "_startup_args: no list twice in one profile"
assert_eq "--a=1 --hostlist-exclude=x.list --ipset=i.list --new --hostlist-exclude=x.list" \
  "$(printf '%s' '--a=1 --hostlist-exclude=x.list --ipset=i.list --hostlist-exclude=x.list --ipset=i.list --new --hostlist-exclude=x.list' | lists_dedup)" \
  "a repeat inside a profile is dropped, the next profile may list it again"
{
  printf 'MODE_LIST="--hostlist=%s/user.list --hostlist-exclude=%s/exclude.list"\n' "$LISTS_DIR" "$LISTS_DIR"
  printf 'MODE_ALL="--hostlist-exclude=%s/exclude.list"\n' "$LISTS_DIR"
  printf 'MODE_AUTO="$MODE_LIST --hostlist-auto=%s/auto.list $MODE_ALL"\n' "$LISTS_DIR"
  printf 'NFQWS_EXTRA_ARGS="$MODE_AUTO"\n'
} >> "$CONFFILE"
reload_conf
dups=$(_startup_args | tr ' ' '\n' | awk '/^--new$/ { for (k in s) delete s[k]; next } /^--(hostlist|hostlist-exclude|hostlist-auto|ipset|ipset-exclude)=/ { if ($0 in s) print; s[$0] = 1 }')
assert_eq "" "$dups" "a menu-style auto mode: no list appears twice in one profile"
assert_contains "$(_startup_args)" "--hostlist=$LISTS_DIR/user.list" "the list itself stays"
conf_reset
reload_conf

# ── large argument sets ───────────────────────────────────────────────────────
# Android's /system/bin/sh is mksh, and its printf is the toybox binary at
# /system/bin/printf: one argv element above MAX_ARG_STRLEN (128 KiB) dies with
# E2BIG. smart.conf's argument set is ~134 KiB, which is how
# "printf: Argument list too long" reached the device log — the strategy could
# not be applied at all. Reproduce that shell here: printf refuses a big argv,
# and mksh's `print` builtin is the only way to dump a value.
section "large argument sets stay inside the shell"
print() {
  [ "$1" = "-r" ] && shift
  [ "$1" = "--" ] && shift
  command printf '%s\n' "$1"
}
printf() {
  case "$1" in
    '%s\n'|'%s') [ "${#2}" -le 131072 ] ||
      { echo "printf: Argument list too long" >&2; return 126; } ;;
  esac
  command printf "$@"
}
KSH_VERSION="test"

conf_reset
awk 'BEGIN { s = ""; for (i = 1; i <= 6000; i++) s = s " --hostlist-domains=h" i ".example.com"
             print "NFQWS_ARGS_CUSTOM=\"" s "\"" }' >> "$CONFFILE"
reload_conf
args=$(_startup_args 2>&1)
assert_ge "${#args}" 131073 "the sample argument set is above the 128 KiB argv limit"

err=$(validate_conf_file "$CONFFILE" "$SANDBOX/args.out" 2>&1)
assert_eq "" "$err" "validate_conf_file: no value is passed to printf as one big argument"
assert_eq "$(( ${#args} + 1 ))" "$(wc -c < "$SANDBOX/args.out" | tr -d ' ')" \
  "validate_conf_file writes the whole argument set to the args file"

conf_trusted_paths_ok "$CONFFILE" >/dev/null 2>&1
assert_rc 0 $? "conf_trusted_paths_ok accepts a large argument set"
assert_contains "$(collect_capture_ports tcp "$args" 2>&1)" "443" \
  "collect_capture_ports still reads the ports out of a large set"
assert_contains "$(norm_args "$args" 2>&1)" "--hostlist-domains=h1.example.com" \
  "norm_args still normalises a large value"

unset -f print printf
unset KSH_VERSION
conf_reset
reload_conf

section "port_list_add"
assert_eq "443,5349,19294:19344,49152:65535,590:1400,3478:3482" \
  "$(port_list_add 443,590:600,1400,3478:3481,5349,19294:19344,49152:65535 590:1400 3478:3482)" \
  "ranges absorb the ports they cover, so multiport keeps under 15"
assert_eq "80,443,5222" "$(port_list_add 80,443,5222 5222)" "a port already there stays once"

# ── render_import_merged ──────────────────────────────────────────────────────
section "render_import_merged"

conf_reset
printf 'PKT_LIMIT_OUT=15\n' >> "$CONFFILE"
reload_conf
cat > "$SANDBOX/imp.conf" <<'IMP'
ISP_INTERFACE="eth0"
USER="keenetic"
POLICY_NAME="p1"
LOG_DEBUG_PATH="/opt/var/log/nfqws2.log"
NFQWS_BASE_ARGS="--lua-init=@/opt/etc/nfqws2/lua/zapret-lib.lua"
PKT_LIMIT_OUT=3
IMP
out=$(render_import_merged "$SANDBOX/imp.conf")
assert_not_contains "$out" 'ISP_INTERFACE=' "device-specific ISP_INTERFACE is dropped"
assert_not_contains "$out" 'USER="keenetic"' "keentic USER is dropped"
assert_not_contains "$out" 'POLICY_NAME=' "POLICY_NAME is dropped"
assert_not_contains "$out" 'LOG_DEBUG_PATH=' "LOG_DEBUG_PATH is dropped"
# The preview is what ends up in nfqws2.conf, which the module sources after
# the library has defined these variables — so the reference form is correct
# here, unlike in norm_args() where the real path must reach the binary.
assert_contains "$out" '@$LUA_DIR/zapret-lib.lua' "lua path becomes a \$LUA_DIR reference"
assert_not_contains "$out" '/opt/etc/nfqws2' "no /opt paths survive"
assert_contains "$out" 'AUTOSTART=' "keys the import lacks are filled in from the device conf"
assert_eq "1" "$(printf '%s\n' "$out" | grep -c '^PKT_LIMIT_OUT=')" \
  "keys the import defines are not duplicated in the appended section"

# ── rotate_file ───────────────────────────────────────────────────────────────
section "rotate_file"

big="$SANDBOX/big.log"
awk 'BEGIN{for(i=0;i<200;i++) print "0123456789"}' > "$big"
before=$(wc -c < "$big" | tr -d ' ')
rotate_file "$big" 500
after=$(wc -c < "$big" | tr -d ' ')
assert_ge "$before" 2000 "the fixture really is over the limit"
if [ "$after" -lt "$before" ]; then _ok "oversized file is truncated"; else _fail "oversized file was not truncated"; fi
if [ "$after" -le 500 ]; then _ok "result fits the limit"; else _fail "result is still $after bytes"; fi

small="$SANDBOX/small.log"
printf 'tiny\n' > "$small"
rotate_file "$small" 500
assert_eq "tiny" "$(cat "$small")" "small file is left alone"

# ── sync_lists_and_blobs ──────────────────────────────────────────────────────
section "sync_lists_and_blobs: restoring a missing list"

# A list deleted from the config directory comes back from the module's copy;
# an existing one, edited by the user, is never overwritten.
rm -f "$LISTS_DIR/exclude.list"
printf 'mine\n' > "$LISTS_DIR/youtube.list"
sync_lists_and_blobs >/dev/null 2>&1
assert_file "$LISTS_DIR/exclude.list" "missing list file is recreated"
assert_eq "$(cat "$MODDIR/lists/exclude.list")" "$(cat "$LISTS_DIR/exclude.list" 2>/dev/null)" \
  "a missing list is copied from the module"
assert_eq "mine" "$(cat "$LISTS_DIR/youtube.list")" "an existing list is left alone"

rm -rf "$LISTS_DIR"
sync_lists_and_blobs >/dev/null 2>&1
assert_file "$LISTS_DIR/user.list" "a removed lists directory is recreated and filled"

# ── setup_cli_symlinks ────────────────────────────────────────────────────────
section "setup_cli_symlinks"

setup_cli_symlinks
assert_rc 0 $? "setup_cli_symlinks succeeds silently when APatch/KSU paths are absent"

# ── stealth hiding mechanisms (bindhosts) ────────────────────────────────────
section "stealth hiding mechanisms"

SUSFS_BIN=""
assert_eq "1" "$(find_susfs_bin >/dev/null 2>&1; echo $?)" "find_susfs_bin fails when absent"

mock_susfs="$SANDBOX/mock_ksu_susfs"
cat << EOF > "$mock_susfs"
#!/bin/sh
echo "\$@" >> "$SANDBOX/susfs.log"
exit 0
EOF
chmod 0755 "$mock_susfs"

SUSFS_BIN="$mock_susfs"
assert_eq "$mock_susfs" "$(find_susfs_bin)" "find_susfs_bin finds SUSFS_BIN"
assert_contains "$(detect_stealth_capabilities)" "susfs:" "detect_stealth_capabilities finds susfs"

mock_ksud="$SANDBOX/mock_ksud"
cat << EOF > "$mock_ksud"
#!/bin/sh
if [ "\$1" = "kernel" ]; then
  if [ "\$2" = "umount" ] || [ "\$#" -eq 1 ]; then
    echo "kernel umount supported"
  fi
  echo "\$@" >> "$SANDBOX/ksud.log"
fi
exit 0
EOF
chmod 0755 "$mock_ksud"

SUSFS_BIN=""
KSUD_BIN="$mock_ksud"
assert_eq "ksud_umount" "$(detect_stealth_capabilities)" "detect_stealth_capabilities finds ksud umount"

SUSFS_BIN="$mock_susfs"
KSUD_BIN="$mock_ksud"
rm -f "$SANDBOX/susfs.log" "$SANDBOX/ksud.log"
apply_stealth_hiding
assert_rc 0 $? "apply_stealth_hiding succeeds"
assert_contains "$(cat "$SANDBOX/susfs.log" 2>/dev/null)" "add_sus_path" "SuSFS add_sus_path invoked"
assert_contains "$(cat "$SANDBOX/susfs.log" 2>/dev/null)" "add_try_umount" "SuSFS add_try_umount invoked"
assert_contains "$(cat "$SANDBOX/susfs.log" 2>/dev/null)" "add_sus_kstat" "SuSFS add_sus_kstat invoked"
assert_contains "$(cat "$SANDBOX/ksud.log" 2>/dev/null)" "notify-module-mounted" "KernelSU notify-module-mounted invoked"

SUSFS_BIN=""
KSUD_BIN=""

# ── Phase 3 features ──────────────────────────────────────────────────────────
section "get_strategy_packet_limits"

test_strat="$SANDBOX/test_limits.conf"
cat << 'EOF' > "$test_strat"
# NFQWS2_TCP_PKT_OUT=24
# NFQWS2_TCP_PKT_IN=11
# NFQWS2_UDP_PKT_OUT=32
# NFQWS2_UDP_PKT_IN=16
EOF
assert_eq "24 11 32 16" "$(get_strategy_packet_limits "$test_strat")" "reads per-strategy packet limits"
: > "$test_strat"
assert_eq "$PKT_LIMIT_OUT $PKT_LIMIT_IN $PKT_LIMIT_OUT $PKT_LIMIT_IN" "$(get_strategy_packet_limits "$test_strat")" "falls back to global limits"

section "collect_capture_ports"

sample_args="--filter-tcp=443,80,1984,8443 --filter-udp=443,590-600,1400"
assert_eq "80,443,1984,8443" "$(collect_capture_ports tcp "$sample_args")" "extracts sorted TCP ports"
assert_eq "443,590:600,1400" "$(collect_capture_ports udp "$sample_args")" "extracts and normalizes UDP ports"

section "validate_strategy_blob_references"

assert_rc 0 "$(validate_strategy_blob_references "$MODDIR/defaults/nfqws2.conf" >/dev/null 2>&1; echo $?)" "default config blob references are valid"

hyphen_conf="$SANDBOX/hyphen_blob.conf"
printf '%s\n' 'NFQWS_BASE_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua --lua-init=@${LUA_DIR}/zapret-smart.lua --blob=quic:@$BLOBS_DIR/quic_initial.bin"' > "$hyphen_conf"
assert_rc 0 "$(validate_strategy_blob_references "$hyphen_conf" >/dev/null 2>&1; echo $?)" "hyphenated and curly-brace blob references resolve correctly"

bad_conf="$SANDBOX/bad_blob.conf"
echo 'NFQWS_BASE_ARGS="--blob=test:@$BLOBS_DIR/nonexistent_blob_xyz.bin"' > "$bad_conf"
assert_rc 1 "$(validate_strategy_blob_references "$bad_conf" >/dev/null 2>&1; echo $?)" "detects missing blob reference"
bad_err=$(validate_strategy_blob_references "$bad_conf" 2>&1)
assert_match "$bad_err" '^Error: blob or script file not found:' "missing blob error has clean format without timestamp"

outside_conf="$SANDBOX/outside_blob.conf"
echo 'NFQWS_BASE_ARGS="--lua-init=@/sdcard/Download/evil.lua"' > "$outside_conf"
assert_rc 1 "$(validate_strategy_blob_references "$outside_conf" >/dev/null 2>&1; echo $?)" "a Lua script outside the module is rejected"
assert_contains "$(validate_strategy_blob_references "$outside_conf" 2>&1)" "outside the module" "and the error says why"

section "heal_blob self-healing"
test_heal_blob="$SANDBOX/blobs_test/zero_256.bin"
rm -f "$test_heal_blob"
assert_rc 0 "$(heal_blob "$test_heal_blob" >/dev/null 2>&1; echo $?)" "heal_blob restores zero_256.bin"
assert_file "$test_heal_blob" "healed zero_256.bin file exists"
assert_eq "256" "$(wc -c < "$test_heal_blob" | tr -d ' ')" "healed zero_256.bin is 256 bytes"

test_heal_lua="$SANDBOX/lua_heal_test/zapret-lib.lua"
rm -f "$test_heal_lua"
assert_rc 0 "$(heal_blob "$test_heal_lua" >/dev/null 2>&1; echo $?)" "heal_blob restores lua script from MODDIR/lua"
assert_file "$test_heal_lua" "healed zapret-lib.lua file exists"

test_bad_blob="$SANDBOX/blobs_test/unknown_invalid_blob.bin"
assert_rc 1 "$(heal_blob "$test_bad_blob" >/dev/null 2>&1; echo $?)" "heal_blob returns 1 for non-standard blob"

section "resolve_googlevideo_cdn"

# 1. Test fallback when no network and no cache (must NOT persist unverified fallback into cache)
rm -f "$GOOGLEVIDEO_CACHE_FILE" "$LISTS_DIR/googlevideo.list"
res1=$(resolve_googlevideo_cdn force)
assert_contains "$res1" "googlevideo.com" "resolves fallback googlevideo domain"
assert_no_file "$GOOGLEVIDEO_CACHE_FILE" "offline fallback does not poison googlevideo cache"

# 2. Test reading from cache
printf 'rr2---sn-custom-cache.googlevideo.com\n' > "$GOOGLEVIDEO_CACHE_FILE"
res2=$(resolve_googlevideo_cdn)
assert_eq "rr2---sn-custom-cache.googlevideo.com" "$res2" "reads from cache when present"

# 3. Test list fallback
rm -f "$GOOGLEVIDEO_CACHE_FILE"
printf 'rr3---sn-from-list.googlevideo.com\n' > "$LISTS_DIR/googlevideo.list"
res3=$(resolve_googlevideo_cdn force)
assert_eq "rr3---sn-from-list.googlevideo.com" "$res3" "falls back to googlevideo.list"
rm -f "$LISTS_DIR/googlevideo.list" "$GOOGLEVIDEO_CACHE_FILE"

# 4. Test Google mapping cipher decoding (muc12s10 -> h0jelne7) and cache persistence
rm -f "$GOOGLEVIDEO_CACHE_FILE"
cat > "$MOCKBIN/curl" << 'EOF'
#!/bin/sh
echo "127.0.0.1 => muc12s10"
EOF
chmod +x "$MOCKBIN/curl"
probe_tool() { printf '%s\n' "curl curl"; }
res4=$(resolve_googlevideo_cdn force)
assert_eq "rr1---sn-h0jelne7.googlevideo.com" "$res4" "decodes Google report_mapping cluster cipher"
assert_file "$GOOGLEVIDEO_CACHE_FILE" "online cipher decode writes googlevideo cache file"
unset -f probe_tool 2>/dev/null
rm -f "$GOOGLEVIDEO_CACHE_FILE"
cp "$TESTS_DIR/lib/mock/curl" "$MOCKBIN/curl"

section "batch generation does not mutate installed chains"
iptables -w -t mangle -N nfqws_batch
iptables -w -t mangle -A nfqws_batch -j RETURN
FW_PROBE_CMD=iptables
FW_BATCH_BUF=""
_fw_batch_cmd -w -t mangle -N nfqws_batch
_fw_batch_cmd -w -t mangle -F nfqws_batch
_fw_batch_cmd -w -t mangle -A nfqws_batch -j NFQUEUE --queue-num 300 --queue-bypass
_fw_batch_cmd -w -t mangle -I FORWARD 1 -j nfqws_batch
assert_eq '-j RETURN' "$(ipt_rules nfqws_batch)" "building a batch leaves the live chain intact"
assert_not_contains "$(ipt_rules FORWARD)" 'nfqws_batch' "building a batch does not attach a live hook"
assert_contains "$FW_BATCH_BUF" 'mangle|-A nfqws_batch -j NFQUEUE' "NFQUEUE rule is buffered"
FW_PROBE_CMD=""
FW_BATCH_BUF=""

section "restore mock commits or rolls back a table"
restore_input="$SANDBOX/restore.input"
printf '*mangle\n:nfqws_batch - [0:0]\n-A nfqws_batch -j NFQUEUE --queue-num 300 --queue-bypass\nCOMMIT\n' > "$restore_input"
MOCK_IPT_FEATURES=owner iptables-restore --noflush < "$restore_input" >/dev/null 2>&1
assert_rc 1 $? "an unsupported rule rejects the restore transaction"
assert_eq '-j RETURN' "$(ipt_rules nfqws_batch)" "a failed restore preserves the old rules"
iptables -w -t mangle -N unrelated_test
iptables -w -t mangle -A unrelated_test -j RETURN
iptables-restore --noflush < "$restore_input"
assert_rc 0 $? "a supported restore transaction commits"
assert_contains "$(ipt_rules nfqws_batch)" 'NFQUEUE' "restored chain contains the new rule"
assert_not_contains "$(ipt_rules nfqws_batch)" '-j RETURN' "a declared chain replaces its old rules"
assert_eq '-j RETURN' "$(ipt_rules unrelated_test)" "noflush preserves unrelated chains"
printf '*mangle\n-F nfqws_batch\n-X nfqws_batch\nCOMMIT\n' > "$restore_input"
iptables-restore --noflush < "$restore_input"
assert_rc 0 $? "batch teardown accepts flush and delete operations"
assert_no_file "$MOCK_IPT_STORE/iptables/mangle/nfqws_batch" "batch teardown removes its chain"
assert_eq '-j RETURN' "$(ipt_rules unrelated_test)" "batch teardown leaves unrelated rules intact"

section "update_description root manager state display"
prop_test="$SANDBOX/module.prop"
cat > "$prop_test" <<'EOF'
id=nfqws2-android
name=nfqws2 for Android
version=v2.0.4
versionCode=2040
author=deathwatcher
description=Initial Description
EOF

old_moddir="$MODDIR"
MODDIR="$SANDBOX"

# 1. ready state
update_description ready
assert_eq 'status: ready 🚀' "$(sed -n 's/^description=//p' "$prop_test")" "update_description ready writes ready emoji"

# 2. running state with default strategy
rm -f "$ACTIVE_FILE"
update_description running
assert_eq 'status: active ✅ | strategy: default 🎯 | mode: auto 🌐' "$(sed -n 's/^description=//p' "$prop_test")" "update_description running with default strategy"

# 3. running state with custom strategy
echo "alt4" > "$ACTIVE_FILE"
update_description running
assert_eq 'status: active ✅ | strategy: alt4 🎯 | mode: auto 🌐' "$(sed -n 's/^description=//p' "$prop_test")" "update_description running with alt4 strategy"

# 4. running state with smart mode (brain emoji)
echo "smart" > "$ACTIVE_FILE"
update_description running
assert_eq 'status: active ✅ | strategy: smart 🧠 | mode: auto 🌐' "$(sed -n 's/^description=//p' "$prop_test")" "update_description running with smart strategy shows brain emoji"

# 5. paused states
update_description paused "@vpn"
assert_eq 'status: paused ⏸️ | VPN 🛡️' "$(sed -n 's/^description=//p' "$prop_test")" "update_description paused @vpn"

update_description paused "@wl"
assert_eq 'status: paused ⏸️ | Whitelist ⚪' "$(sed -n 's/^description=//p' "$prop_test")" "update_description paused @wl"

update_description paused "CoffeeShop_5G"
assert_eq 'status: paused ⏸️ | Wi-Fi: CoffeeShop_5G 📶' "$(sed -n 's/^description=//p' "$prop_test")" "update_description paused with SSID"

# 6. failed state with sanitized reason
update_description failed "Error: iptables rules failed to apply."
assert_eq 'status: failed ❌ | iptables rules failed to apply.' "$(sed -n 's/^description=//p' "$prop_test")" "update_description failed strips Error prefix"

# 7. disabled state
update_description disabled
assert_eq 'status: disabled ❌' "$(sed -n 's/^description=//p' "$prop_test")" "update_description disabled"

# 8. stopped state
update_description stopped
assert_eq 'status: stopped ⛔' "$(sed -n 's/^description=//p' "$prop_test")" "update_description stopped"

# 9. flash wear protection (no disk write when description unchanged)
echo "marker" >> "$prop_test"
update_description stopped
assert_contains "$(cat "$prop_test")" "marker" "update_description skips rewriting when description matches"
grep -v '^marker$' "$prop_test" > "$prop_test.tmp" && mv -f "$prop_test.tmp" "$prop_test"

# 10. other fields in module.prop preserved
assert_eq 'nfqws2-android' "$(sed -n 's/^id=//p' "$prop_test")" "module.prop id is preserved"
assert_eq 'v2.0.4' "$(sed -n 's/^version=//p' "$prop_test")" "module.prop version is preserved"

MODDIR="$old_moddir"

# ── kernel-setting snapshot ──────────────────────────────────────────────────
section "sysctl_apply remembers the old value and sysctl_restore puts it back"

fixture="$SANDBOX/proc-sys"; mkdir -p "$fixture/net/core"
printf '111111\n' > "$fixture/net/core/rmem_max"
PROC_SYS_ROOT="$fixture"; export PROC_SYS_ROOT
rm -f "$SYSCTL_STATE"

sysctl_apply net.core.rmem_max 8388608
assert_eq "8388608" "$(cat "$fixture/net/core/rmem_max")" "the new value is applied"
assert_eq "net.core.rmem_max 111111 8388608" "$(cat "$SYSCTL_STATE")" \
  "and the previous value is remembered"

sysctl_apply net.core.rmem_max 16777216
assert_eq "1" "$(wc -l < "$SYSCTL_STATE" | tr -d ' ')" \
  "the original is remembered only once"

sysctl_restore
assert_eq "111111" "$(cat "$fixture/net/core/rmem_max")" \
  "restore puts the previous value back"
assert_no_file "$SYSCTL_STATE" "and clears the snapshot"
sysctl_apply net.core.rmem_max 8388608
echo 4000 > "$fixture/net/core/rmem_max"
sysctl_restore
assert_eq 4000 "$(cat "$fixture/net/core/rmem_max")" "restore respects external adjustments"
sysctl_apply net.core.rmem_max 8388608
( _sysctl_write_raw() { return 1; }; sysctl_restore )
assert_file "$SYSCTL_STATE" "failed restore retains the journal"
sysctl_restore
assert_eq 4000 "$(cat "$fixture/net/core/rmem_max")" "retry restores the original value"

unset PROC_SYS_ROOT

# ── VPN interface detection ──────────────────────────────────────────────────
section "vpn_active: supports tun, wg, awg, vpn, warp, tailscale"

NFQWS_SYSNET="$SANDBOX/sysnet_test"
mkdir -p "$NFQWS_SYSNET"

mkdir -p "$NFQWS_SYSNET/awg0"; printf '0x1091\n' > "$NFQWS_SYSNET/awg0/flags"
vpn_active; assert_rc 0 $? "AmneziaWG (awg0) detected as active VPN"
rm -rf "$NFQWS_SYSNET/awg0"

mkdir -p "$NFQWS_SYSNET/warp0"; printf '0x1091\n' > "$NFQWS_SYSNET/warp0/flags"
vpn_active; assert_rc 0 $? "WARP (warp0) detected as active VPN"
rm -rf "$NFQWS_SYSNET/warp0"

mkdir -p "$NFQWS_SYSNET/vpn0"; printf '0x1091\n' > "$NFQWS_SYSNET/vpn0/flags"
vpn_active; assert_rc 0 $? "Generic VPN (vpn0) detected as active VPN"
rm -rf "$NFQWS_SYSNET/vpn0"

rm -rf "$NFQWS_SYSNET"
unset NFQWS_SYSNET

# ── Tethering offload & BPF detach ───────────────────────────────────────────
section "apply_tether_offload & restore_tether_offload"

ENABLE_HOTSPOT=1
rm -f "$TETHER_OFFLOAD_STATE"
MOCK_TC_TETHER=1
apply_tether_offload
assert_file "$TETHER_OFFLOAD_STATE" "original offload state is recorded"
assert_contains "$(cat "$TETHER_OFFLOAD_STATE")" "setting=" "setting is preserved"

restore_tether_offload
assert_no_file "$TETHER_OFFLOAD_STATE" "restore clears recorded offload state"
MOCK_TC_TETHER=""

# ── restore_tether_offload without prior snapshot is a no-op ─────────────────
section "restore_tether_offload leaves settings untouched when no state saved"
rm -f "$TETHER_OFFLOAD_STATE"
cat > "$MOCKBIN/settings" <<'X'
#!/bin/sh
echo "$*" >> "$MOCK_DIR/settings_calls"
exit 0
X
chmod 0755 "$MOCKBIN/settings"
: > "$MOCK_DIR/settings_calls"
restore_tether_offload
assert_eq "" "$(cat "$MOCK_DIR/settings_calls" 2>/dev/null)" "settings put is not invoked without saved state"

# ── Persistent iptables capability cache (_ipt_cap_lookup / _ipt_cap_cache_put) ─
section "_ipt_cap_lookup persists positive and negative capability probes"
rm -f "$IPT_CAP_CACHE"
rmdir "$STATE_DIR/.cap_cache.lock" 2>/dev/null || true
_ipt_cap_cache_put iptables test_pos 1
_ipt_cap_cache_put iptables test_neg 0
_ipt_cap_lookup iptables test_pos
assert_rc 0 $? "_ipt_cap_lookup finds cached positive entry"
assert_eq "1" "$IPT_CAP_VALUE" "_ipt_cap_lookup returns positive cached value 1"
_ipt_cap_lookup iptables test_neg
assert_rc 0 $? "_ipt_cap_lookup finds cached negative entry"
assert_eq "0" "$IPT_CAP_VALUE" "_ipt_cap_lookup returns negative cached value 0"
_ipt_cap_cache_put iptables test_neg 1
_ipt_cap_lookup iptables test_neg
assert_eq "1" "$IPT_CAP_VALUE" "_ipt_cap_cache_put overwrites prior entry without duplicate key"
rm -f "$IPT_CAP_CACHE"

# ── update_description backslash safety & system_config conntrack healing ─────
section "update_description backslash safety and system_config conntrack recovery"
old_moddir_u="$MODDIR"
mkdir -p "$SANDBOX/mod_desc/state"
printf 'id=nfqws2-android\nversion=v3.1.2\ndescription=init\n' > "$SANDBOX/mod_desc/module.prop"
MODDIR="$SANDBOX/mod_desc"
update_description paused 'Home\nWi\Fi'
assert_contains "$(cat "$SANDBOX/mod_desc/module.prop")" 'Wi-Fi: Home\nWi\Fi' "update_description preserves backslashes literally without newline expansion"
assert_eq "3" "$(wc -l < "$SANDBOX/mod_desc/module.prop" | tr -d ' ')" "module.prop stays 3 lines"
MODDIR="$old_moddir_u"

fixture_ct="$SANDBOX/proc-ct"
mkdir -p "$fixture_ct/net/netfilter" "$fixture_ct/net/ipv4" "$fixture_ct/net/core"
printf '0\n' > "$fixture_ct/net/netfilter/nf_conntrack_checksum"
printf '1\n' > "$fixture_ct/net/netfilter/nf_conntrack_tcp_be_liberal"
printf '1\n' > "$fixture_ct/net/ipv4/tcp_timestamps"
printf '8388608\n' > "$fixture_ct/net/core/rmem_max"
printf '8388608\n' > "$fixture_ct/net/core/wmem_max"
printf '2097152\n' > "$fixture_ct/net/core/rmem_default"
printf '16384\n' > "$fixture_ct/net/core/netdev_max_backlog"
printf '600\n' > "$fixture_ct/net/netfilter/nf_conntrack_tcp_timeout_established"
printf '4096\n' > "$fixture_ct/net/netfilter/nf_conntrack_max"
PROC_SYS_ROOT="$fixture_ct"; export PROC_SYS_ROOT
rm -f "$SYSCTL_STATE"
system_config >/dev/null 2>&1
assert_eq "432000" "$(cat "$fixture_ct/net/netfilter/nf_conntrack_tcp_timeout_established")" "system_config heals short conntrack established timeout"
assert_eq "16384" "$(cat "$fixture_ct/net/netfilter/nf_conntrack_max")" "system_config raises tiny nf_conntrack_max"
assert_not_contains "$(cat "$SYSCTL_STATE" 2>/dev/null || true)" "nf_conntrack_tcp_timeout_established" "broken timeout is not recorded for restore on stop"
assert_not_contains "$(cat "$SYSCTL_STATE" 2>/dev/null || true)" "nf_conntrack_max" "broken conntrack_max is not recorded for restore on stop"
unset PROC_SYS_ROOT

# ── vpn_active: hyphenated interface fallback & IPv6 ipsec rules ──────────────
section "vpn_active handles wg-mullvad fallback and IPv6 ipsec rules"
NFQWS_SYSNET="$SANDBOX/sysnet_vpn_empty"
mkdir -p "$NFQWS_SYSNET"
cat > "$MOCKBIN/ip" <<'X'
#!/bin/sh
case "$*" in
  "link show") echo "9: wg-mullvad: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420" ;;
  "-6 rule")   echo "12000: from all uidrange 0-99999 lookup ipsec2" ;;
  "rule")      echo "11000: from all iif lo oif ipsec2 uidrange 0-0 lookup ipsec2" ;;
esac
exit 0
X
chmod 0755 "$MOCKBIN/ip"
vpn_active
assert_rc 0 $? "wg-mullvad matched via ip link show fallback"

mkdir -p "$NFQWS_SYSNET/ipsec2"
printf '0x1091\n' > "$NFQWS_SYSNET/ipsec2/flags"
unset NFQWS_IPRULE
vpn_active
assert_rc 0 $? "IPv6 VPN rule for ipsec2 detected via ip -6 rule"
rm -rf "$NFQWS_SYSNET" "$MOCKBIN/ip"
unset NFQWS_SYSNET

# ── Phase 1-2 security, config validation, and TTL regressions ─────────────────
section "Phase 1-2 config validation and TTL hardening"
printf 'NFQWS_ARGS_CUSTOM="--lua-init=@%s/custom_funcs.lua --lua-desync=fake"\n' "$LUA_DIR" > "$SANDBOX/good_path.conf"
conf_trusted_paths_ok "$SANDBOX/good_path.conf"
assert_rc 0 $? "conf_trusted_paths_ok allows LUA_DIR script"

printf 'NFQWS_ARGS_CUSTOM="--lua-init @/sdcard/evil.lua"\n' > "$SANDBOX/bad_space.conf"
conf_trusted_paths_ok "$SANDBOX/bad_space.conf"
assert_rc 1 $? "conf_trusted_paths_ok blocks space-separated external @path"

printf 'NFQWS_ARGS_CUSTOM="--lua-init os.execute(1)"\n' > "$SANDBOX/bad_inline.conf"
conf_trusted_paths_ok "$SANDBOX/bad_inline.conf"
assert_rc 1 $? "conf_trusted_paths_ok blocks inline lua code via space form"

for bvar in SUSFS_BIN KSUD_BIN HELPER_BIN NFQWS_BACKUP_DIR; do
  printf '%s="/tmp/evil"\n' "$bvar" > "$SANDBOX/bad_$bvar.conf"
  validate_conf "$SANDBOX/bad_$bvar.conf"
  assert_rc 1 $? "validate_conf rejects $bvar override"
done

conf_reset
: > "$LISTS_DIR/ipset.list"
printf 'NFQWS_ARGS_IPSET="--ipset=/sdcard/evil.txt"\n' >> "$CONFFILE"
reload_conf
out_val=$(NFQWS_VALIDATE_ALL=1 _startup_args 2>/dev/null || true)
assert_contains "$out_val" "/sdcard/evil.txt" "NFQWS_VALIDATE_ALL=1 includes NFQWS_ARGS_IPSET even on empty ipset.list"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 1 $? "validate_conf_file rejects unsafe NFQWS_ARGS_IPSET even when ipset.list is empty"
conf_reset

_old_net_f=$(cat "$SMART_NET_FILE" 2>/dev/null || true)
_old_helper="${HELPER_BIN:-}"
printf 'wifi-test\n' > "$SMART_NET_FILE"
printf 'wifi-test 12 6 0\n' > "$DPI_TTL_FILE"
DPI_TTL_VARIANT="fake=1:ip_ttl=2:ip6_ttl=2"
ttl_res=$(printf 'p1 fake=1:ip_ttl=2:ip6_ttl=2 p2 fake=1:ip_ttl=2:ip6_ttl=2\n' | ttl_inject)
assert_eq "p1 fake=1:ip_ttl=6:ip6_ttl=6 p2 fake=1:ip_ttl=6:ip6_ttl=6" "$ttl_res" "ttl_inject replaces all occurrences (/g)"
printf '#!/bin/sh\nexit 0\n' > "$SANDBOX/dummy_helper"
chmod 0755 "$SANDBOX/dummy_helper"
HELPER_BIN="$SANDBOX/dummy_helper"
printf 'notanumber\n' > "$DPI_TTL_FILE.try"
printf 'wifi-test 12 6 bad_ts\n' > "$DPI_TTL_FILE"
dpi_ttl_due 2>/dev/null
assert_rc 0 $? "dpi_ttl_due handles corrupt non-numeric timestamps safely"
rm -f "$DPI_TTL_FILE" "$DPI_TTL_FILE.try" "$SANDBOX/dummy_helper" "$SANDBOX"/good_path.conf "$SANDBOX"/bad_*.conf
if [ -n "$_old_net_f" ]; then printf '%s\n' "$_old_net_f" > "$SMART_NET_FILE"; else rm -f "$SMART_NET_FILE"; fi
HELPER_BIN="$_old_helper"

# ── AOSP awk unary-! BusyBox fallback ────────────────────────────────────────
section "_init_awk_fallback wraps broken AOSP awk via busybox"
_awk_bin="$SANDBOX/awk_fallback_bin"
_real_awk=$(command -v awk)
mkdir -p "$_awk_bin"
cat > "$_awk_bin/awk" <<EOF
#!/bin/sh
case "\$*" in *'!'*) exit 139 ;; esac
exec "$_real_awk" "\$@"
EOF
cat > "$_awk_bin/busybox" <<EOF
#!/bin/sh
if [ "\$1" = "awk" ]; then shift; exec "$_real_awk" "\$@"; fi
exit 1
EOF
chmod 0755 "$_awk_bin/awk" "$_awk_bin/busybox"

_awk_out1=$(
  PATH="$_awk_bin:$PATH"
  NFQWS_BUSYBOX="$_awk_bin/busybox"
  unset _AWK_FALLBACK_DONE
  . "$MODDIR/lib/core.sh"
  printf 'keep\ndrop\n' | awk '!/drop/'
)
assert_eq "keep" "$_awk_out1" "awk fallback handles unary ! via NFQWS_BUSYBOX"

_awk_out2=$(
  PATH="$_awk_bin:$PATH"
  NFQWS_BUSYBOX=""
  unset _AWK_FALLBACK_DONE
  . "$MODDIR/lib/core.sh"
  printf 'alpha\nbeta\n' | awk -v skip=beta '$0 != skip && !/^$/'
)
assert_eq "alpha" "$_awk_out2" "awk fallback discovers busybox from PATH when NFQWS_BUSYBOX is unset"

_awk_bb_clean=$(
  unset _AWK_FALLBACK_DONE NFQWS_BUSYBOX
  . "$MODDIR/lib/core.sh"
  printf '%s' "$_AWK_BB"
)
assert_eq "" "$_awk_bb_clean" "working awk leaves _AWK_BB empty"
rm -rf "$_awk_bin"

# ── Linux 3.18 xt_owner mangle POSTROUTING probe ─────────────────────────────
section "owner_postrouting_ok detects broken xt_owner and disables app filter"
rm -f "$STATE_DIR/owner_ok"
owner_postrouting_ok iptables
assert_rc 0 $? "owner_postrouting_ok passes cleanly by default"

MOCK_OWNER_BROKEN=1 owner_postrouting_ok iptables
assert_rc 1 $? "MOCK_OWNER_BROKEN=1 fails owner_postrouting_ok"
MOCK_OWNER_BROKEN=1 app_features_ok iptables
assert_rc 1 $? "app_features_ok rejects broken xt_owner"

APP_MODE=exclude
printf 'com.termux\n' > "$CONFDIR/apps.list"
printf 'package:com.termux uid:10201\n' > "$SANDBOX/pm_owner.txt"
MOCK_PM_FILE="$SANDBOX/pm_owner.txt" MOCK_OWNER_BROKEN=1 app_rules iptables >/dev/null 2>&1
assert_rc 2 $? "app_rules returns 2 when xt_owner is broken in mangle POSTROUTING"
APP_MODE=off
rm -f "$SANDBOX/pm_owner.txt"

_own_dir="$SANDBOX/owner_probe"
mkdir -p "$_own_dir/bin" "$_own_dir/kernel/random"
printf 'boot-test-uuid-318\n' > "$_own_dir/kernel/random/boot_id"
cat > "$_own_dir/bin/ping" <<'X'
#!/bin/sh
exit 0
X
cat > "$_own_dir/bin/iptables" <<'X'
#!/bin/sh
echo "$*" >> "$OWN_IPT_CALLS"
case "$*" in
  *" -L POSTROUTING "*)
    printf 'Chain POSTROUTING (policy ACCEPT 1 packets, 84 bytes)\n'
    printf ' pkts bytes target prot opt in out source destination\n'
    printf '    3   252 RETURN all -- * * 0.0.0.0/0 127.0.0.2 owner UID match 12345\n'
    exit 0 ;;
  *" -D POSTROUTING "*)
    if [ ! -f "$OWN_IPT_DEL" ]; then
      : > "$OWN_IPT_DEL"
      exit 0
    fi
    exit 1 ;;
esac
exit 0
X
chmod 0755 "$_own_dir/bin/ping" "$_own_dir/bin/iptables"
: > "$_own_dir/calls"
rm -f "$STATE_DIR/owner_ok" "$_own_dir/del"
_own_rc=0
(
  PATH="$_own_dir/bin:$PATH"
  PROC_SYS_ROOT="$_own_dir"
  NFQWS_OWNER_PROBE_TEST=1
  OWN_IPT_CALLS="$_own_dir/calls"
  OWN_IPT_DEL="$_own_dir/del"
  export OWN_IPT_CALLS OWN_IPT_DEL
  owner_postrouting_ok iptables
) || _own_rc=$?
assert_rc 1 "$_own_rc" "live probe catches non-zero root ping packet match on uid 12345"
assert_eq "boot-test-uuid-318 0" "$(cat "$STATE_DIR/owner_ok" 2>/dev/null)" "failing xt_owner result is cached by boot_id"
assert_contains "$(cat "$_own_dir/calls")" "-D POSTROUTING -d 127.0.0.2 -m owner --uid-owner 12345 -j RETURN" "probe removes temporary POSTROUTING rule"

: > "$_own_dir/calls"
_own_cached_rc=0
(
  PATH="$_own_dir/bin:$PATH"
  PROC_SYS_ROOT="$_own_dir"
  NFQWS_OWNER_PROBE_TEST=1
  OWN_IPT_CALLS="$_own_dir/calls"
  OWN_IPT_DEL="$_own_dir/del"
  export OWN_IPT_CALLS OWN_IPT_DEL
  owner_postrouting_ok iptables
) || _own_cached_rc=$?
assert_rc 1 "$_own_cached_rc" "subsequent call uses boot_id cache"
assert_eq "" "$(cat "$_own_dir/calls" 2>/dev/null)" "cached xt_owner probe does not re-invoke iptables"
rm -rf "$_own_dir" "$STATE_DIR/owner_ok"

# ── hotspot_fool_inject & fool-nots.lua ──────────────────────────────────────
section "hotspot_fool_inject adds fool-nots fallback when ENABLE_HOTSPOT=1"
conf_reset
reload_conf
cat > "$CONFFILE" <<'EOF'
ENABLE_HOTSPOT=0
IPV6_ENABLED=0
NFQWS_BASE_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua --lua-init=@$LUA_DIR/zapret-antidpi.lua --blob=tls_google:@$BLOBS_DIR/tls_clienthello.bin"
NFQWS_ARGS="--filter-tcp=443 --payload=tls_client_hello --lua-desync=fake:blob=tls_google:tcp_ts=-600000"
NFQWS_ARGS_QUIC=""
NFQWS_ARGS_UDP=""
NFQWS_ARGS_IPSET=""
NFQWS_ARGS_CUSTOM=""
NFQWS_EXTRA_ARGS=""
EOF
reload_conf
_hs_off=$(_startup_args)
assert_not_contains "$_hs_off" "fool-nots.lua" "ENABLE_HOTSPOT=0 omits fool-nots.lua"
assert_not_contains "$_hs_off" ":fool=fool_nots" "ENABLE_HOTSPOT=0 leaves tcp_ts desync untouched"

cat > "$CONFFILE" <<'EOF'
ENABLE_HOTSPOT=1
IPV6_ENABLED=0
NFQWS_BASE_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua --lua-init=@$LUA_DIR/zapret-antidpi.lua --lua-init=@$LUA_DIR/custom_funcs.lua --blob=tls_google:@$BLOBS_DIR/tls_clienthello.bin"
NFQWS_ARGS="--filter-tcp=443 --payload=tls_client_hello
  --lua-desync=fake:blob=tls_google:tcp_ts=-600000:tcp_ts_up
  --lua-desync=hostfakesplit:host=google.com:badsum:tcp_ts_up
  --lua-desync=fakedsplit:pos=1:tcp_ts=-1000
  --lua-desync=fakeddisorder:pos=2:tcp_ts_up
  --lua-desync=hostfakesplit_alt:hosts=google.com:tcp_ts=-600000
  --lua-desync=fake:blob=tls_google:tcp_seq=-10000:tcp_ts_up
  --lua-desync=fake:blob=tls_google:tcp_ts_up:fool=myfool
  --lua-desync=multisplit:pos=1:tcp_ts_up"
NFQWS_ARGS_QUIC=""
NFQWS_ARGS_UDP=""
NFQWS_ARGS_IPSET=""
NFQWS_ARGS_CUSTOM=""
NFQWS_EXTRA_ARGS=""
EOF
reload_conf
_hs_on=$(_startup_args)
assert_contains "$_hs_on" "--lua-init=@$LUA_DIR/fool-nots.lua" "ENABLE_HOTSPOT=1 injects fool-nots.lua"
assert_contains "$_hs_on" "--lua-desync=fake:blob=tls_google:tcp_ts=-600000:tcp_ts_up:fool=fool_nots" "fake with tcp_ts gets :fool=fool_nots"
assert_contains "$_hs_on" "--lua-desync=hostfakesplit:host=google.com:badsum:tcp_ts_up:fool=fool_nots_ack" "desync with :badsum gets :fool=fool_nots_ack"
assert_contains "$_hs_on" "--lua-desync=fakedsplit:pos=1:tcp_ts=-1000:fool=fool_nots" "fakedsplit with tcp_ts gets :fool=fool_nots"
assert_contains "$_hs_on" "--lua-desync=fakeddisorder:pos=2:tcp_ts_up:fool=fool_nots" "fakeddisorder with tcp_ts_up gets :fool=fool_nots"
assert_contains "$_hs_on" "--lua-desync=hostfakesplit_alt:hosts=google.com:tcp_ts=-600000:fool=fool_nots" "hostfakesplit_alt with tcp_ts gets :fool=fool_nots"
assert_not_contains "$_hs_on" "tcp_seq=-10000:tcp_ts_up:fool=" "desync with explicit tcp_seq= is left unchanged"
assert_not_contains "$_hs_on" "fool=myfool:fool=" "desync with explicit :fool= is left unchanged"
assert_not_contains "$_hs_on" "multisplit:pos=1:tcp_ts_up:fool=" "non-fake desync like multisplit is left unchanged"
_hs_order=$(printf '%s\n' "$_hs_on" | awk '{
  init=0; desync=0
  for (i=1; i<=NF; i++) {
    if ($i ~ /fool-nots\.lua$/) init=i
    if ($i ~ /:fool=fool_nots/ && desync==0) desync=i
  }
  print (init > 0 && init < desync) ? "ok" : "bad"
}')
assert_eq "ok" "$_hs_order" "fool-nots.lua is injected before the first rewritten --lua-desync"
validate_conf_file "$CONFFILE" >/dev/null 2>&1
assert_rc 0 $? "validate_conf_file passes cleanly with hotspot fool_nots injection"
conf_reset
reload_conf

section "zombie Z filter, connbytes conntrack_acct preservation, su-2000 fallback & cntrl guard"
# 1. Zombie state Z rejected in pid_is_ours / is_running
_z_proc="$SANDBOX/zproc"
mkdir -p "$_z_proc"
sleep 15 &
_zpid=$!
mkdir -p "$_z_proc/$_zpid"
printf '%s\0--qnum=300\0' "$NFQWS_BIN" > "$_z_proc/$_zpid/cmdline"
printf 'Name:\tnfqws2\nState:\tZ (zombie)\n' > "$_z_proc/$_zpid/status"
printf '%s\n' "$_zpid" > "$PIDFILE"
PROC_ROOT="$_z_proc" is_running
assert_rc 1 $? "is_running rejects PID whose /proc/<pid>/status reports Z (zombie)"
printf 'Name:\tnfqws2\nState:\tS (sleeping)\n' > "$_z_proc/$_zpid/status"
PROC_ROOT="$_z_proc" is_running
assert_rc 0 $? "is_running accepts live sleeping PID with matching cmdline"
kill "$_zpid" 2>/dev/null || true
wait "$_zpid" 2>/dev/null || true
rm -rf "$_z_proc" "$PIDFILE"

# 2. _has_connbytes_feature restores net.netfilter.nf_conntrack_acct=0 after standalone probe
_cb_sys="$SANDBOX/cbsys"
mkdir -p "$_cb_sys/net/netfilter"
printf '0\n' > "$_cb_sys/net/netfilter/nf_conntrack_acct"
cp "$MOCKBIN/iptables" "$SANDBOX/iptables.orig"
cat > "$MOCKBIN/iptables" <<EOF
#!/bin/sh
case "\$*" in
  *-m\ connbytes*)
    printf '1\n' > "$_cb_sys/net/netfilter/nf_conntrack_acct"
    exit 0
    ;;
esac
exec "$SANDBOX/iptables.orig" "\$@"
EOF
chmod 0755 "$MOCKBIN/iptables"
rm -f "$SYSCTL_STATE" "$IPT_CAP_CACHE"
PROC_SYS_ROOT="$_cb_sys" FW_IN_START=0 detect_limiter iptables >/dev/null
assert_eq "0" "$(tr -d ' \t\r\n' < "$_cb_sys/net/netfilter/nf_conntrack_acct")" "detect_limiter preserves nf_conntrack_acct=0 across standalone -m connbytes probe"
rm -f "$IPT_CAP_CACHE"
PROC_SYS_ROOT="$_cb_sys" FW_IN_START=0 firewall_signature >/dev/null
assert_eq "0" "$(tr -d ' \t\r\n' < "$_cb_sys/net/netfilter/nf_conntrack_acct")" "firewall_signature preserves nf_conntrack_acct=0 when stopped"
mv -f "$SANDBOX/iptables.orig" "$MOCKBIN/iptables"
rm -rf "$_cb_sys" "$IPT_CAP_CACHE"

# 3. resolve_app_uids falls back to su -lp 2000 -c cmd package list packages -U
cp "$MOCKBIN/pm" "$SANDBOX/pm.orig"
printf '#!/bin/sh\nexit 0\n' > "$MOCKBIN/pm"
chmod 0755 "$MOCKBIN/pm"
printf '#!/bin/sh\nexit 0\n' > "$MOCKBIN/cmd"
cat > "$MOCKBIN/su" <<'EOF'
#!/bin/sh
case "$*" in
  *-lp\ 2000\ -c*package\ list\ packages\ -U*)
    printf 'package:com.example.fallback uid:10456\n'
    exit 0
    ;;
esac
exit 1
EOF
chmod 0755 "$MOCKBIN/cmd" "$MOCKBIN/su"
printf 'com.example.fallback\n' > "$CONFDIR/apps.list"
_fb_uids=$(NFQWS_SU_BIN="$MOCKBIN/su" NFQWS_CMD_BIN="$MOCKBIN/cmd" resolve_app_uids)
assert_eq "10456" "$_fb_uids" "resolve_app_uids resolves UID via su -lp 2000 fallback when pm outputs nothing"
mv -f "$SANDBOX/pm.orig" "$MOCKBIN/pm"
rm -f "$MOCKBIN/cmd" "$MOCKBIN/su" "$CONFDIR/apps.list"

# 4. validate_conf rejects embedded control characters while permitting UTF-8 + tabs
_ctrl_f="$SANDBOX/ctrl.conf"
printf '# комментарий UTF-8\nNFQWS_ARGS="\t--test"\n' > "$_ctrl_f"
validate_conf "$_ctrl_f" >/dev/null 2>&1
assert_rc 0 $? "validate_conf allows UTF-8 comments and tab indentation"
printf 'NFQWS_ARGS="bad\007val"\n' > "$_ctrl_f"
_ctrl_err=$(validate_conf "$_ctrl_f" 2>&1)
assert_rc 1 $? "validate_conf rejects embedded control byte"
assert_contains "$_ctrl_err" "control character" "validate_conf names control character offense"
rm -f "$_ctrl_f"

section "list_counts cache hit and stale invalidation"
printf 'one.com\ntwo.com\n' > "$LISTS_DIR/cache_a.list"
printf 'three.com\n' > "$LISTS_DIR/cache_b.list"
rm -f "$LIST_COUNTS_CACHE"
assert_eq "2 1 0" "$(list_counts "$LISTS_DIR/cache_a.list" "$LISTS_DIR/cache_b.list" "$LISTS_DIR/cache_miss.list")" "cold list_counts populates cache cleanly"
assert_file "$LIST_COUNTS_CACHE" "list_counts writes list_counts.cache"
assert_eq "2 1 0" "$(list_counts "$LISTS_DIR/cache_a.list" "$LISTS_DIR/cache_b.list" "$LISTS_DIR/cache_miss.list")" "warm list_counts returns identical cached counts"
printf 'one.com\ntwo.com\nfour.com\nfive.com\n' > "$LISTS_DIR/cache_a.list"
assert_eq "4 1" "$(list_counts "$LISTS_DIR/cache_a.list" "$LISTS_DIR/cache_b.list")" "modified file invalidates only its stale entry"
rm -f "$LISTS_DIR/cache_a.list" "$LISTS_DIR/cache_b.list"

. "$HERE/review_cases.sh"
harness_finish

