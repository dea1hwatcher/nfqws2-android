#!/bin/sh
# End-to-end tests for bin/nfqws2-ctl, run against a sandbox copy of the module
# with stub Android tools. This is the interface the WebUI talks to, so the
# shape of its output is a contract, not an implementation detail.
#
# Note on style: ctl() stores its result in $ctl_out/$ctl_rc rather than
# printing, so assertions read the variable instead of `$(ctl ...)` — a command
# substitution would run ctl in a subshell and capture nothing.

HERE=$(cd "$(dirname "$0")" && pwd)
TESTS_DIR=$(cd "$HERE/.." && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
. "$TESTS_DIR/lib/harness.sh"

sandbox_init
# The test shell needs the same paths and helpers the module uses ($CONFFILE,
# $LISTS_DIR, list_count…) to inspect what the ctl did. The ctl itself sources
# its own copy from the sandbox, so this is purely for the assertions.
load_common
conf_reset
printf 'WATCHDOG=0\n' >> "$CONFFILE"

# ── json-status: the WebUI's only data source ─────────────────────────────────
section "json-status: stopped service"

ctl json-status
assert_rc 0 "$ctl_rc" "exits 0"
assert_contains "$ctl_out" '"running":false' "reports running=false"
assert_contains "$ctl_out" '"pid":""' "reports an empty pid"
assert_contains "$ctl_out" '"uptime":0' "reports uptime 0"

for key in running pid uptime strategy version mode limiter pkt_limit_out pkt_limit_in \
           block_quic app_mode autostart watchdog wakelock_on ipv6 log_level qdrop queue \
           app_uids home_wifi enable_hotspot net_strategy vpn_pause stealth counts; do
  assert_contains "$ctl_out" "\"$key\":" "json-status exposes $key"
done
for key in user auto exclude ipset ipset_exclude apps; do
  assert_contains "$ctl_out" "\"$key\":" "counts exposes $key"
done

section "json-status: numeric fields stay numeric"

# These are spliced into the JSON without quotes; a non-numeric value would make
# the whole document unparseable and take the WebUI down with it.
for key in pkt_limit_out pkt_limit_in block_quic autostart watchdog wakelock_on ipv6 log_level qdrop queue app_uids home_wifi enable_hotspot net_strategy vpn_pause; do
  assert_match "$ctl_out" "\"$key\":[0-9]+" "$key is emitted as a bare number"
done

section "json-status: garbage in the config cannot break the JSON"

conf_reset
printf 'PKT_LIMIT_OUT=abc\nNFQUEUE_NUM=\nLOG_LEVEL=none\n' >> "$CONFFILE"
ctl json-status
assert_rc 0 "$ctl_rc" "still exits 0 with a corrupt config"
assert_match "$ctl_out" '"pkt_limit_out":[0-9]+' "corrupt PKT_LIMIT_OUT degrades to a number"
assert_match "$ctl_out" '"queue":[0-9]+' "empty NFQUEUE_NUM degrades to a number"
assert_match "$ctl_out" '"log_level":[0-9]+' "non-numeric LOG_LEVEL degrades to a number"
assert_no_match "$ctl_out" '"pkt_limit_out":"' "no numeric field is ever quoted"

section "json-status: running service"

conf_reset
# Starting the whole service would build ~260 iptables rules through the stub,
# which costs minutes on this machine and is covered by test_service.sh instead:
# here only the daemon is started, so is_running() has a pidfile to check.
# The pidfile has to point at our binary, since is_running() verifies that the
# process really is this module's nfqws2 — a stray sleep would not do.
"$MODDIR/bin/nfqws2" --daemon --pidfile="$CONFDIR/state/nfqws2.pid" >/dev/null 2>&1
FAKE_PID=$(cat "$CONFDIR/state/nfqws2.pid" 2>/dev/null)
date +%s > "$CONFDIR/state/started_at"

ctl is-running
assert_rc 0 "$ctl_rc" "is-running returns 0 for our daemon"
ctl json-status
assert_contains "$ctl_out" '"running":true' "reports running=true"
assert_contains "$ctl_out" "\"pid\":\"$FAKE_PID\"" "pid matches the pidfile"
assert_match "$ctl_out" '"uptime":[0-9]+' "uptime is reported"

kill "$FAKE_PID" 2>/dev/null
wait "$FAKE_PID" 2>/dev/null
rm -f "$CONFDIR/state/nfqws2.pid" "$CONFDIR/state/started_at"
ctl is-running
assert_rc 1 "$ctl_rc" "is-running returns 1 without a pidfile"

section "json-status: a broken started_at never reaches the arithmetic"

# A value the arithmetic cannot take ("12x", "1+", "(") makes `$((now - st))`
# fail, and the variable is left empty after a failed assignment — the payload
# then carries `"uptime":` with no number, which is not valid JSON, and
# json-status is the contract the whole WebUI parses. An empty or non-numeric
# word is worse still in a quieter way: arithmetic reads it as 0, so uptime comes
# out as `now`, i.e. "57 years". Both have to degrade to a plain 0.
"$MODDIR/bin/nfqws2" --daemon --pidfile="$CONFDIR/state/nfqws2.pid" >/dev/null 2>&1
BROKEN_PID=$(cat "$CONFDIR/state/nfqws2.pid" 2>/dev/null)
for bad in '' 'garbage' '-5' '12x' '1+' '(' '2 2'; do
  printf '%s' "$bad" > "$CONFDIR/state/started_at"
  ctl json-status
  assert_rc 0 "$ctl_rc" "started_at=[$bad] still exits 0"
  assert_no_match "$ctl_out" 'arithmetic|Syntax error|not found' \
    "started_at=[$bad] produces no arithmetic error"
  assert_contains "$ctl_out" '"uptime":0' "started_at=[$bad] degrades to uptime 0"
done

# And a real timestamp must still be used as one.
printf '%s' "$(( $(date +%s) - 42 ))" > "$CONFDIR/state/started_at"
ctl json-status
assert_match "$ctl_out" '"uptime":4[0-9]' "a valid started_at still yields the real uptime"

kill "$BROKEN_PID" 2>/dev/null
wait "$BROKEN_PID" 2>/dev/null
rm -f "$CONFDIR/state/nfqws2.pid" "$CONFDIR/state/started_at"

# a VPN pause is recorded as @vpn inside HOME_PAUSED_FILE — there is no separate
# vpn_paused state file anymore, and json-status reports the reason verbatim
printf '@vpn' > "$HOME_PAUSED_FILE"
ctl json-status
assert_contains "$ctl_out" '"paused":"@vpn"' "json-status reports paused=@vpn for a VPN pause"
rm -f "$HOME_PAUSED_FILE"

# ── set ───────────────────────────────────────────────────────────────────────
section "set: value validation"

ctl set VPN_PAUSE 1
assert_rc 0 "$ctl_rc" "VPN_PAUSE accepts 1"
ctl get-conf
assert_contains "$ctl_out" 'VPN_PAUSE="1"' "VPN_PAUSE is written to the config"
ctl set VPN_PAUSE 2
assert_rc 1 "$ctl_rc" "VPN_PAUSE rejects 2"

ctl set CALLS_BYPASS 1
assert_rc 0 "$ctl_rc" "CALLS_BYPASS accepts 1"
ctl get-conf
assert_contains "$ctl_out" 'CALLS_BYPASS="1"' "CALLS_BYPASS is written to the config"
ctl set CALLS_BYPASS 2
assert_rc 1 "$ctl_rc" "CALLS_BYPASS rejects 2"

ctl set FILTER_TTL_ICMP 0
assert_rc 0 "$ctl_rc" "FILTER_TTL_ICMP accepts 0"
ctl get-conf
assert_contains "$ctl_out" 'FILTER_TTL_ICMP="0"' "FILTER_TTL_ICMP is written to the config"
ctl set FILTER_TTL_ICMP 2
assert_rc 1 "$ctl_rc" "FILTER_TTL_ICMP rejects 2"
ctl set FILTER_TTL_ICMP 1
assert_rc 0 "$ctl_rc" "FILTER_TTL_ICMP accepts 1"

ctl set BLOCK_QUIC 1
assert_rc 0 "$ctl_rc" "BLOCK_QUIC accepts 1"
ctl get-conf
assert_contains "$ctl_out" 'BLOCK_QUIC="1"' "the value is written to the config"

ctl set BLOCK_QUIC 2
assert_rc 1 "$ctl_rc" "BLOCK_QUIC rejects 2"

ctl set PKT_LIMIT_OUT 15
assert_rc 0 "$ctl_rc" "PKT_LIMIT_OUT accepts 15"
ctl set PKT_LIMIT_OUT 0
assert_rc 1 "$ctl_rc" "PKT_LIMIT_OUT rejects 0"
ctl set PKT_LIMIT_OUT 16
assert_rc 1 "$ctl_rc" "PKT_LIMIT_OUT rejects 16"

printf 'com.termux\n' > "$CONFDIR/apps.list"
ctl set APP_MODE include
assert_rc 0 "$ctl_rc" "APP_MODE accepts include"
ctl set APP_MODE whatever
assert_rc 1 "$ctl_rc" "APP_MODE rejects an unknown mode"

ctl set NFQWS_ARGS "--lua-desync=fake"
assert_rc 1 "$ctl_rc" "set refuses parameters outside the allow-list"

ctl set BLOCK_QUIC
assert_rc 1 "$ctl_rc" "set without a value fails"

section "set-mode"

ctl set-mode list
assert_rc 0 "$ctl_rc" "set-mode list is accepted"
ctl get-conf
assert_contains "$ctl_out" 'NFQWS_EXTRA_ARGS="$MODE_LIST"' "mode is stored as a MODE_ reference"

ctl set-mode nonsense
assert_rc 1 "$ctl_rc" "set-mode rejects an unknown mode"

# ── lists ─────────────────────────────────────────────────────────────────────
section "get-list / save-list-b64"

ctl get-list user
assert_rc 0 "$ctl_rc" "get-list user works"
assert_contains "$ctl_out" "youtube.com" "get-list returns the seeded contents"

ctl save-list-b64 user "$(b64 'one.example.com
two.example.com')"
assert_rc 0 "$ctl_rc" "save-list-b64 works"
assert_eq "2" "$(list_count "$CONFDIR/lists/user.list")" "the list is replaced"

ctl get-list nosuchlist
assert_rc 1 "$ctl_rc" "an unknown list name is rejected"

section "add-domain"

printf 'first.example.com' > "$CONFDIR/lists/user.list"   # deliberately no trailing newline
ctl add-domain "https://WWW.Example.COM/some/path"
assert_rc 0 "$ctl_rc" "add-domain accepts a URL"
assert_contains "$ctl_out" "example.com" "the domain is lowercased and normalised"
assert_eq "2" "$(list_count "$CONFDIR/lists/user.list")" "the previous entry survives the append"

ctl add-domain "https://www.example.com/"
assert_eq "2" "$(list_count "$CONFDIR/lists/user.list")" "an existing domain is not duplicated"

ctl add-domain "not a domain"
assert_rc 1 "$ctl_rc" "add-domain rejects garbage"

ctl add-domain "!!!" "???"
assert_rc 1 "$ctl_rc" "add-domain rejects multiple invalid domains"
assert_eq "2" "$(list_count "$CONFDIR/lists/user.list")" "user.list remains untouched after invalid domains"

ctl clear-auto
assert_rc 0 "$ctl_rc" "clear-auto works"
assert_eq "0" "$(list_count "$CONFDIR/lists/auto.list")" "auto.list is emptied"

ctl reset-lists
assert_rc 0 "$ctl_rc" "reset-lists works"
assert_eq "$(list_count "$MODDIR/defaults/lists/user.list")" "$(list_count "$CONFDIR/lists/user.list")" \
  "user.list is back to the shipped default"

# ── config ────────────────────────────────────────────────────────────────────
section "save-conf-b64"

ctl save-conf-b64 "$(b64 'A=1
B="x"')"
assert_rc 0 "$ctl_rc" "a valid config is accepted"
ctl get-conf
assert_contains "$ctl_out" 'A=1' "the new config is in place"

ctl save-conf-b64 "$(b64 'A=`id`')"
assert_rc 1 "$ctl_rc" "a config with a backtick is rejected"

ctl save-conf-b64 "$(b64 'A=$(id)')"
assert_rc 1 "$ctl_rc" "a config with command substitution is rejected"

ctl save-conf-b64 "$(b64 '')"
assert_rc 1 "$ctl_rc" "an empty config is rejected"

assert_file "$CONFFILE.bak" "a backup of the previous config is kept"

# ── check / dry-run ───────────────────────────────────────────────────────────
section "check and dry-run"

ctl check
assert_rc 0 "$ctl_rc" "check succeeds on valid config"
assert_contains "$ctl_out" "OK" "check reports OK"

ctl dry-run
assert_rc 0 "$ctl_rc" "dry-run alias succeeds"

MOCK_NFQWS_DRY_RUN_FAIL=1
export MOCK_NFQWS_DRY_RUN_FAIL
ctl check
assert_rc 1 "$ctl_rc" "check reports failure when dry-run fails"
assert_contains "$ctl_out" "Ошибка проверки" "failure is announced"

ctl save-conf-b64 "$(b64 'NFQWS_BASE_ARGS="--invalid"')"
assert_rc 1 "$ctl_rc" "save-conf-b64 rejects config failing dry-run"
unset MOCK_NFQWS_DRY_RUN_FAIL

# ── strategies ────────────────────────────────────────────────────────────────
section "strategies"

ctl list-strategies
assert_rc 0 "$ctl_rc" "list-strategies works"
assert_contains "$ctl_out" "alt13" "a shipped strategy is listed"
# "default" is not a file — it means "use the shipped nfqws2.conf" — so the ctl
# deliberately does not list it; the WebUI prepends it itself.
assert_not_contains "$ctl_out" "default" "default is not a real strategy file"
assert_eq "$(printf '%s\n' "$ctl_out" | sort -u | wc -l | tr -d ' ')" \
          "$(printf '%s\n' "$ctl_out" | wc -l | tr -d ' ')" "the list has no duplicates"

mkdir -p "$CONFDIR/strategies"
printf 'NFQWS_ARGS="--filter-tcp=443"\n' > "$CONFDIR/strategies/mine.conf"
ctl list-strategies
assert_contains "$ctl_out" "mine" "user strategies are listed too"

ctl get-strategy
assert_rc 0 "$ctl_rc" "get-strategy works"

ctl set-strategy alt13
assert_rc 0 "$ctl_rc" "set-strategy applies a shipped strategy"
ctl get-conf
# Shipped strategies already reference $LUA_DIR/$BLOBS_DIR, exactly like the
# default config does — the config is sourced by the module, so the reference
# form is what should end up in it. What must NOT survive is a keenetic path.
assert_contains "$ctl_out" '@$LUA_DIR/' "the strategy keeps \$LUA_DIR references"
assert_not_contains "$ctl_out" "/opt/etc/nfqws2" "no keenetic paths survive the rewrite"
ctl get-strategy
assert_eq "alt13" "$ctl_out" "the active strategy is recorded"

ctl set-strategy nosuchstrategy
assert_rc 1 "$ctl_rc" "an unknown strategy is rejected"

ctl set-strategy alt13 restart
assert_rc 0 "$ctl_rc" "set-strategy alt13 restart succeeds when stopped"
ctl get-strategy
assert_eq "alt13" "$ctl_out" "set-strategy restart updates active strategy"

ctl set-strategy default
assert_rc 0 "$ctl_rc" "set-strategy default works"
ctl get-strategy
assert_eq "default" "$ctl_out" "the active strategy is back to default"

# ── imports ───────────────────────────────────────────────────────────────────
section "imports"

imp=$(b64 'NFQWS_ARGS="--filter-tcp=443"
ISP_INTERFACE="eth0"
PKT_LIMIT_OUT=3')
ctl import-add-b64 "$(b64 'my-config')" "$imp"
assert_rc 0 "$ctl_rc" "a keenetic config is imported"
assert_contains "$ctl_out" "my-config" "the import is stored under its name"

ctl list-imports
assert_contains "$ctl_out" "my-config" "the import is listed"

ctl get-import-merged-b64 "my-config"
assert_rc 0 "$ctl_rc" "the merged preview is produced"
preview=$(printf '%s' "$ctl_out" | base64 -d 2>/dev/null)
assert_not_contains "$preview" "ISP_INTERFACE=" "the preview drops ISP_INTERFACE"
assert_contains "$preview" "AUTOSTART=" "the preview fills in Android settings"

# strategies written for other nfqws2 builds may carry options this binary doesnt know
imp=$(b64 '# e.g. NFQWS_ARGS_CUSTOM="--made-up-option=auto"
NFQWS_BASE_ARGS="--made-up-option=auto
                 --lua-init=@/opt/etc/nfqws2/lua/zapret-lib.lua"
NFQWS_ARGS="--filter-tcp=443 --made-up-option --payload=tls_client_hello
            --lua-desync=fake:blob=tls_clienthello
            --made-up-option=auto"
ISP_INTERFACE="eth0"')
ctl import-add-b64 "$(b64 'foreign')" "$imp"
assert_rc 0 "$ctl_rc" "a config with a foreign option is still imported"
assert_contains "$ctl_out" "removed	--made-up-option" "the removed option is reported"
f=$(cat "$CONFDIR/imports/foreign.conf")
assert_not_contains "$f" "made-up" "the foreign option is gone from every line"
assert_contains "$f" 'NFQWS_BASE_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua"' "a value left empty on its first line joins the next one"
assert_contains "$f" '--filter-tcp=443 --payload=tls_client_hello' "a mid-line option leaves no gap"
assert_contains "$f" '--lua-desync=fake:blob=tls_clienthello"' "a closing quote moves up to the last argument"
ctl import-add-b64 "$(b64 'clean')" "$(b64 'NFQWS_ARGS="--filter-tcp=443"
TCP_PORTS=443')"
assert_not_contains "$ctl_out" "removed" "a clean config reports nothing"

ctl import-add-b64 "$(b64 'not-a-config')" "$(b64 'just some text')"
assert_rc 1 "$ctl_rc" "a non-keenetic file is rejected"

# nfqws2 runs as root: an imported config may not point it at Lua outside the module
ctl import-add-b64 "$(b64 'evil-lua')" "$(b64 'NFQWS_ARGS="--lua-init=@/sdcard/evil.lua"
TCP_PORTS=443')"
assert_rc 1 "$ctl_rc" "an import with Lua outside the module is rejected"
assert_no_file "$CONFDIR/imports/evil-lua.conf" "and nothing is stored"

ctl get-import-merged-b64 "../etc/passwd"
assert_rc 1 "$ctl_rc" "path traversal in get-import-merged is rejected"
ctl delete-import "../etc/passwd"
assert_rc 1 "$ctl_rc" "path traversal in delete-import is rejected"
ctl rename-import "../etc/passwd" "x"
assert_rc 1 "$ctl_rc" "path traversal in rename-import is rejected"

ctl rename-import "my-config" "renamed-import"
assert_rc 0 "$ctl_rc" "an import can be renamed"
assert_contains "$ctl_out" "renamed-import" "the new name is reported"
assert_no_file "$CONFDIR/imports/my-config.conf" "the old file is gone"

ctl delete-import "renamed-import"
assert_rc 0 "$ctl_rc" "an import can be deleted"
assert_no_file "$CONFDIR/imports/renamed-import.conf" "the file is really gone"

# ── logs ──────────────────────────────────────────────────────────────────────
section "logs"

printf 'line one\nline two\nline three\n' > "$CONFDIR/logs/service.log"
ctl get-logs service 2
assert_rc 0 "$ctl_rc" "get-logs works"
assert_contains "$ctl_out" "line three" "the tail includes the newest line"
assert_not_contains "$ctl_out" "line one" "the tail respects the requested count"

ctl get-logs service abc
assert_rc 0 "$ctl_rc" "a non-numeric line count falls back instead of failing"
assert_contains "$ctl_out" "line one" "the fallback keeps everything"

ctl get-logs nfqws 5
assert_contains "$ctl_out" "пусто" "an empty log reports (пусто) rather than nothing"

ctl clear-logs
assert_rc 0 "$ctl_rc" "clear-logs works"
assert_eq "1" "$(grep -c . "$CONFDIR/logs/service.log")" "service.log is truncated"
assert_contains "$(cat "$CONFDIR/logs/service.log")" "user action: logs cleared" "keeping one line: who cleared it"

# Log state-modifying actions to service log; read-only operations not logged
section "user actions are logged"
: > "$CONFDIR/logs/service.log"
ctl status >/dev/null; ctl get-list user >/dev/null; ctl smart-status >/dev/null
assert_eq "0" "$(grep -c 'user action' "$CONFDIR/logs/service.log")" "reading the state is not an action"
ctl set SMART_LEARN 0
assert_contains "$(cat "$CONFDIR/logs/service.log")" "user action: setting SMART_LEARN=0" "a setting change is logged with its value"
ctl smart-reset all
assert_contains "$(cat "$CONFDIR/logs/service.log")" "user action: smart mode: cleared all learned data (all networks)" "forgetting everything learned is logged"
assert_contains "$(cat "$CONFDIR/logs/smart.log")" "user action: smart mode: cleared all learned data" "in the smart mode log too, where it will be looked for"
ctl smart-reset mobile-25001
assert_contains "$(cat "$CONFDIR/logs/service.log")" "cleared learned data for network mobile-25001" "forgetting one network names it"
ctl add-domain example.org
assert_contains "$(cat "$CONFDIR/logs/service.log")" "user action: added domain example.org" "a domain added by hand"
ctl set SMART_LEARN 1

section "smart-turbo"
ctl smart-turbo 300
assert_rc 0 "$ctl_rc" "smart-turbo enables"
assert_file "$SMART_TURBO_FILE" "turbo file created"
assert_contains "$ctl_out" "300" "turbo output confirms duration"
assert_contains "$(cat "$CONFDIR/logs/service.log")" "turbo learning" "user action logged"
ctl smart-turbo off
assert_rc 0 "$ctl_rc" "smart-turbo turns off"
assert_no_file "$SMART_TURBO_FILE" "turbo file removed"

# ── backup & export ───────────────────────────────────────────────────────────
section "backup and export"

ctl backup-create "$(b64 '{"m3_monochrome":"true"}')"
assert_rc 0 "$ctl_rc" "backup-create works"
b64_bak="$(printf '%s' "$ctl_out" | cut -f3)"
bak_name="$(printf '%s' "$ctl_out" | cut -f1)"
assert_match "$ctl_out" "nfqws2-backup-.*\.tar" "backup-create outputs archive name"

ctl backup-create "$(b64 '{"m3_monochrome":"true"}')" "$SANDBOX/nonexistent_dir"
assert_rc 1 "$ctl_rc" "backup-create fails on nonexistent directory"
assert_contains "$ctl_out" "Папка не существует или в неё нельзя записать" "backup-create prints error message on nonexistent directory"

mkdir -p "$SANDBOX/custom_backup"
ctl backup-create "$(b64 '{"m3_monochrome":"true"}')" "$SANDBOX/custom_backup"
assert_rc 0 "$ctl_rc" "backup-create works with custom valid directory"
assert_eq "1" "$(ls "$SANDBOX/custom_backup"/nfqws2-backup-*.tar 2>/dev/null | wc -l | tr -d ' ')" "archive created in custom directory"
rm -rf "$SANDBOX/custom_backup"

ctl backup-list
assert_rc 0 "$ctl_rc" "backup-list works"
assert_match "$ctl_out" "nfqws2-backup-.*\.tar" "backup-list lists created archive"

if [ -n "$b64_bak" ]; then
  ctl backup-restore-b64 "$b64_bak"
  assert_rc 0 "$ctl_rc" "backup-restore-b64 works"
  assert_contains "$ctl_out" "$(b64 '{"m3_monochrome":"true"}')" "backup-restore-b64 returns ui state"
fi

if [ -n "$bak_name" ]; then
  ctl backup-restore "$bak_name"
  assert_rc 0 "$ctl_rc" "backup-restore from the backups directory works"
  assert_contains "$ctl_out" "$(b64 '{"m3_monochrome":"true"}')" "backup-restore returns ui state"
fi

# A hand-made archive is attacker-reachable (any app writes to Download) and the
# module runs as root: only the members this module writes may be restored.
evil_dir="$SANDBOX/evil_backup"; rm -rf "$evil_dir"; mkdir -p "$evil_dir/lists"
printf 'nfqws2-backup 1\n' > "$evil_dir/BACKUP"
printf 'x\n' > "$evil_dir/lists/user.list"
printf 'echo pwn\n' > "$evil_dir/evil.sh"
(cd "$evil_dir" && tar -cf "$SANDBOX/evil_extra.tar" .) 2>/dev/null
ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_extra.tar" | tr -d '\n')"
assert_rc 1 "$ctl_rc" "an archive with a file outside the backup allowlist is rejected"
assert_contains "$ctl_out" "недопустимые файлы" "and the error says the archive is not allowed"

# The picked-file path validates the same way, not only the base64 upload path.
cp "$SANDBOX/evil_extra.tar" "$NFQWS_BACKUP_DIR/nfqws2-backup-planted.tar"
ctl backup-restore nfqws2-backup-planted.tar
assert_rc 1 "$ctl_rc" "a planted archive in the backups directory is rejected too"
assert_contains "$ctl_out" "недопустимые файлы" "and it is rejected for the same reason"
rm -f "$NFQWS_BACKUP_DIR/nfqws2-backup-planted.tar"

# backup-create never writes nested list paths, so they must not be accepted.
evil_nest="$SANDBOX/evil_nest"; rm -rf "$evil_nest"; mkdir -p "$evil_nest/lists/sub"
printf 'nfqws2-backup 1\n' > "$evil_nest/BACKUP"
printf 'x\n' > "$evil_nest/lists/sub/user.list"
(cd "$evil_nest" && tar -cf "$SANDBOX/evil_nest.tar" .) 2>/dev/null
ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_nest.tar" | tr -d '\n')"
assert_rc 1 "$ctl_rc" "a nested list member is rejected"
assert_contains "$ctl_out" "недопустимые файлы" "and the nested archive is reported as not allowed"

# Nothing is unpacked to disk, so a symlink member is inert: it must not make
# the restore read a foreign file. This is the hole a plain "tar -xf" had.
evil_link="$SANDBOX/evil_link"; rm -rf "$evil_link"; mkdir -p "$evil_link"
printf 'nfqws2-backup 1\n' > "$evil_link/BACKUP"
printf 'SECRET-VIA-LINK\n' > "$SANDBOX/evil_victim"
ln -s "$SANDBOX/evil_victim" "$evil_link/ui.json" 2>/dev/null || true
if [ -L "$evil_link/ui.json" ]; then
  (cd "$evil_link" && tar -cf "$SANDBOX/evil_symlink.tar" .) 2>/dev/null
elif command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1; then
  # Git Bash on Windows refuses symlinks without special rights
  _py=$(command -v python3 2>/dev/null || command -v python)
  "$_py" -c 'import sys,tarfile,io; buf=io.BytesIO(); tf=tarfile.open(fileobj=buf,mode="w"); b=b"nfqws2-backup 1\n"; ti=tarfile.TarInfo("BACKUP"); ti.size=len(b); tf.addfile(ti,io.BytesIO(b)); sl=tarfile.TarInfo("ui.json"); sl.type=tarfile.SYMTYPE; sl.linkname=sys.argv[1]; tf.addfile(sl); tf.close(); sys.stdout.buffer.write(buf.getvalue())' "$SANDBOX/evil_victim" > "$SANDBOX/evil_symlink.tar" 2>/dev/null
fi
if [ -f "$SANDBOX/evil_symlink.tar" ]; then
  ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_symlink.tar" | tr -d '\n')"
  assert_not_contains "$ctl_out" "$(base64 < "$SANDBOX/evil_victim" | tr -d '\n')" "a symlink member is never followed"
fi
rm -rf "$evil_dir" "$evil_nest" "$evil_link" "$SANDBOX"/evil_*.tar "$SANDBOX/evil_victim"

# A restored config is installed and executed as root, so it may not point
# nfqws2 at Lua (or at a log/pidfile) outside the module.
evil_conf="$SANDBOX/evil_conf"; rm -rf "$evil_conf"; mkdir -p "$evil_conf"
printf 'nfqws2-backup 1\n' > "$evil_conf/BACKUP"
cp -f "$CONFFILE" "$evil_conf/nfqws2.conf"
printf 'NFQWS_ARGS="--lua-init=@%s/evil.lua"\n' "$SANDBOX" >> "$evil_conf/nfqws2.conf"
(cd "$evil_conf" && tar -cf "$SANDBOX/evil_conf.tar" .) 2>/dev/null
ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_conf.tar" | tr -d '\n')"
assert_rc 1 "$ctl_rc" "a restored config with Lua outside the module is rejected"
assert_contains "$ctl_out" "не прошёл проверку" "and the config is refused, not installed"

# A restore can carry both a list and a config, and the list is written to
# CONFDIR: pointing --lua-init at it would run attacker data as root.
before_list=$(cat "$LISTS_DIR/user.list" 2>/dev/null)
evil_lua="$SANDBOX/evil_lua"; rm -rf "$evil_lua"; mkdir -p "$evil_lua/lists"
printf 'nfqws2-backup 1\n' > "$evil_lua/BACKUP"
printf 'os.execute("id")\n' > "$evil_lua/lists/user.list"
printf 'NFQWS_ARGS="--lua-init=@%s/lists/user.list"\n' "$CONFDIR" > "$evil_lua/nfqws2.conf"
(cd "$evil_lua" && tar -cf "$SANDBOX/evil_lua.tar" .) 2>/dev/null
ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_lua.tar" | tr -d '\n')"
assert_rc 1 "$ctl_rc" "a config using a restored list as Lua is rejected"
assert_eq "$before_list" "$(cat "$LISTS_DIR/user.list" 2>/dev/null)" "and the list is left untouched"
rm -rf "$evil_lua" "$SANDBOX/evil_lua.tar"

# Strategies are dropped the same way, and an active_strategy that no longer
# resolves falls back to the default instead of leaving the service unstartable.
evil_strat="$SANDBOX/evil_strat"; rm -rf "$evil_strat"; mkdir -p "$evil_strat/strategies"
printf 'nfqws2-backup 1\n' > "$evil_strat/BACKUP"
printf 'NFQWS_ARGS="--lua-init=@%s/evil.lua"\n' "$SANDBOX" > "$evil_strat/strategies/evil.conf"
printf 'NFQWS_ARGS="--lua-init=@$LUA_DIR/zapret-lib.lua"\n' > "$evil_strat/strategies/mine.conf"
printf 'evil\n' > "$evil_strat/active_strategy"
(cd "$evil_strat" && tar -cf "$SANDBOX/evil_strat.tar" .) 2>/dev/null
ctl backup-restore-b64 "$(base64 < "$SANDBOX/evil_strat.tar" | tr -d '\n')"
assert_rc 0 "$ctl_rc" "the archive itself still restores"
assert_no_file "$USER_STRATEGIES_DIR/evil.conf" "a strategy with Lua outside the module is not installed"
assert_file "$USER_STRATEGIES_DIR/mine.conf" "a strategy with module Lua is installed"
assert_eq "default" "$(cat "$ACTIVE_FILE")" "a dangling active_strategy falls back to default"
rm -rf "$evil_conf" "$evil_strat" "$SANDBOX"/evil_*.tar

ctl export-logs
assert_rc 0 "$ctl_rc" "export-logs works"

ctl export-logs "$SANDBOX/nonexistent_dir"
assert_rc 1 "$ctl_rc" "export-logs fails on nonexistent directory"
assert_contains "$ctl_out" "Папка не существует или в неё нельзя записать" "export-logs prints error message on nonexistent directory"

mkdir -p "$SANDBOX/custom_logs"
ctl export-logs "$SANDBOX/custom_logs"
assert_rc 0 "$ctl_rc" "export-logs works with custom valid directory"
assert_eq "1" "$(ls "$SANDBOX/custom_logs"/nfqws2-logs-*.tar 2>/dev/null | wc -l | tr -d ' ')" "log archive created in custom directory"
rm -rf "$SANDBOX/custom_logs"

# Log exports are regenerable snapshots: the newest 10 are kept, older ones do
# not pile up. User backups are a different story and are never pruned.
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
  : > "$NFQWS_BACKUP_DIR/nfqws2-logs-2026010${i}-000000.tar"
  sleep 0.01
done
: > "$NFQWS_BACKUP_DIR/nfqws2-backup-20260101-000000.tar"
ctl export-logs
assert_rc 0 "$ctl_rc" "export-logs works with an existing archive set"
assert_eq "10" "$(ls "$NFQWS_BACKUP_DIR"/nfqws2-logs-*.tar 2>/dev/null | wc -l | tr -d ' ')" "only the newest 10 log archives are kept"
assert_file "$NFQWS_BACKUP_DIR/nfqws2-backup-20260101-000000.tar" "user backups are never pruned"
rm -f "$NFQWS_BACKUP_DIR"/nfqws2-logs-*.tar "$NFQWS_BACKUP_DIR"/nfqws2-backup-*.tar

# ── doctor / status ───────────────────────────────────────────────────────────
section "doctor"

ctl doctor
assert_rc 0 "$ctl_rc" "doctor runs to completion"
assert_match "$ctl_out" "^(ok|warn|fail|info)	" "doctor emits tab-separated severity rows"
assert_contains "$ctl_out" "NFQUEUE" "doctor checks the NFQUEUE target"
assert_contains "$ctl_out" "limiter" "doctor reports the limiter in use"
assert_contains "$ctl_out" "RAM" "doctor reports memory consumption"
assert_contains "$ctl_out" "$(printf 'ok\tvpn\t')" "doctor reports VPN status"
assert_contains "$ctl_out" "$(printf 'info\tstealth\t')" "doctor reports stealth row"
assert_contains "$ctl_out" "$(printf 'info\tnat_fix\t')" "NAT counters are diagnostic, not proof of traffic handling"

MOCK_IPT_NAT_LIST_FILE="$SANDBOX/nat-counters.txt"
export MOCK_IPT_NAT_LIST_FILE
printf 'pkts bytes target prot opt in out source destination\n12 960 MASQUERADE udp -- * rmnet+ 0.0.0.0/0 0.0.0.0/0\n3 240 MASQUERADE udp -- * wlan+ 0.0.0.0/0 0.0.0.0/0\n' > "$MOCK_IPT_NAT_LIST_FILE"
ctl doctor
assert_contains "$ctl_out" 'пакетов прошло: 15' "doctor sums MASQUERADE counters across interfaces"
printf '0 0 MASQUERADE udp -- * * 0.0.0.0/0 0.0.0.0/0\n' > "$MOCK_IPT_NAT_LIST_FILE"
ctl doctor
assert_contains "$ctl_out" 'пакетов прошло: 0' "zero matches are distinguished from a missing NAT rule"
unset MOCK_IPT_NAT_LIST_FILE

printf '@vpn' > "$HOME_PAUSED_FILE"
ctl doctor
assert_contains "$ctl_out" "активен VPN" "doctor reports VPN pause when HOME_PAUSED_FILE contains @vpn"
rm -f "$HOME_PAUSED_FILE"

section "doctor: a killed bench does not hide its leftovers"

ctl doctor
assert_contains "$ctl_out" "$(printf 'ok\tbench\t')" "nothing left behind, nothing alarming"

iptables -w -t mangle -N nfqws_bench_out >/dev/null 2>&1
iptables -w -t mangle -I POSTROUTING 1 -j nfqws_bench_out >/dev/null 2>&1
ctl doctor
assert_contains "$ctl_out" "$(printf 'warn\tbench\t')" "a bench chain in front of the service rules is a warning"
assert_not_contains "$ctl_out" "$(printf 'ok\tbench\t')" "and is never reported as clean"
rm -f "$MOCK_IPT_STORE/iptables/mangle/nfqws_bench_out"

printf '999999\n' > "$STATE_DIR/bench_slot.0.pid"
ctl doctor
assert_contains "$ctl_out" "$(printf 'warn\tbench\t')" "a slot pidfile nobody owns warns too"
echo $$ > "$STATE_DIR/probe.pid"
ctl doctor
assert_contains "$ctl_out" "$(printf 'info\tbench\t')" "while a bench runs, its chains and slots are expected"
rm -f "$STATE_DIR/probe.pid" "$STATE_DIR/bench_slot.0.pid"

section "doctor without kernel features"

MOCK_IPT_FEATURES="multiport NFQUEUE"
export MOCK_IPT_FEATURES
rm -f "$IPT_CAP_CACHE"
ctl doctor
assert_contains "$ctl_out" "нет connbytes" "a kernel without connbytes is reported as connmark_out"
MOCK_IPT_FEATURES="connbytes multiport owner NFQUEUE"
export MOCK_IPT_FEATURES
rm -f "$IPT_CAP_CACHE"

section "status"

ctl status
assert_rc 0 "$ctl_rc" "status works"
assert_contains "$ctl_out" "Служба NFQWS2" "status reports the service state"
assert_contains "$ctl_out" "Режим:" "status reports the mode line"

section "unknown command"

ctl definitely-not-a-command
assert_rc 1 "$ctl_rc" "an unknown command fails"
assert_contains "$ctl_out" "Команды:" "an unknown command prints the usage list"

section "save-list-b64: a failed write is reported instead of OK"

# The write was unchecked and followed by `echo OK`, so a failed mv — a full
# disk, no permission, a directory where the file should be — came back as
# success. The UI shows the output, so the user read "OK" and lost their edits.
# Replacing the list directory temporarily with a regular file makes creating $f.tmp.$$ fail portably.
mv "$LISTS_DIR" "$LISTS_DIR.orig"
: > "$LISTS_DIR"
ctl save-list-b64 user "$(b64 'one
two')"
assert_rc 1 "$ctl_rc" "a failed save exits non-zero"
assert_contains "$ctl_out" "Не удалось сохранить" "and says what failed"
assert_not_contains "$ctl_out" "OK" "and does not claim success"
rm -f "$LISTS_DIR"
mv "$LISTS_DIR.orig" "$LISTS_DIR"

ctl save-list-b64 user "$(b64 'one
two')"
assert_rc 0 "$ctl_rc" "a working save exits 0"
assert_contains "$ctl_out" "OK" "and reports OK"
assert_eq "one" "$(head -n 1 "$LISTS_DIR/user.list")" "the list really is written"
assert_eq "two" "$(tail -n 1 "$LISTS_DIR/user.list")" "with every line of it"

# ── system wrapper (/system/bin/nfqws2-ctl) ──────────────────────────────────
section "system wrapper (/system/bin/nfqws2-ctl)"

wrapper="$MODDIR/system/bin/nfqws2-ctl"
assert_file "$wrapper" "system wrapper exists in sandbox"

# Delegation to ctl
out=$(MODDIR="$MODDIR" sh "$wrapper" status)
assert_rc 0 $? "system wrapper executes status successfully"
assert_contains "$out" "Служба NFQWS2" "system wrapper returns status output"

out=$(MODDIR="$MODDIR" sh "$wrapper" check)
assert_rc 0 $? "system wrapper executes check command"
assert_contains "$out" "OK" "check returns OK through wrapper"

# System CLI commands (zapret2-*)
for cmd in start stop restart status rollback bench; do
  w="$MODDIR/system/bin/zapret2-$cmd"
  assert_file "$w" "zapret2-$cmd wrapper exists in sandbox"
done

out=$(MODDIR="$MODDIR" sh "$MODDIR/system/bin/zapret2-status")
assert_rc 0 $? "zapret2-status executes successfully"
assert_contains "$out" "Служба NFQWS2" "zapret2-status outputs status"

# rollback needs a working snapshot to restore; the smoke test must not depend
# on some earlier section having started the service, nor on a restart left
# holding the service lock by a background helper. Keep WATCHDOG=0 so set-strategy
# default earlier does not leave background watchdog/netwatch daemons racing later
# sections under load.
grep -q '^WATCHDOG=0$' "$CONFFILE" 2>/dev/null || printf 'WATCHDOG=0\n' >> "$CONFFILE"
rm -rf "$CONFDIR/state/service.lock"
save_working_snapshot "$CONFFILE"
out=$(MODDIR="$MODDIR" sh "$MODDIR/system/bin/zapret2-rollback")
assert_rc 0 $? "zapret2-rollback executes successfully"

# Non-root notification
non_root_bin="$SANDBOX/non_root_bin"
mkdir -p "$non_root_bin"
printf '#!/bin/sh\necho 1000\n' > "$non_root_bin/id"
chmod 0755 "$non_root_bin/id"
out=$(MODDIR="" SANDBOX="" PATH="$non_root_bin:$PATH" sh "$wrapper" status 2>&1)
assert_rc 1 $? "system wrapper rejects non-root user"
assert_contains "$out" "требуется root" "wrapper prints root reminder"
rm -rf "$non_root_bin"

# ── list-apps ────────────────────────────────────────────────────────────────
section "list-apps"

mkdir -p "$STATE_DIR"
cat > "$STATE_DIR/apps_cache.json" <<'EOF'
[{"pkg":"com.example.test","name":"Test App","icon":"","system":false}]
EOF

ctl list-apps
assert_rc 0 "$ctl_rc" "list-apps returns 0 when cache exists"
assert_contains "$ctl_out" "com.example.test" "list-apps outputs cached json"

# Auto-invalidation check: if a simulated ref file is newer, it detects it
fake_ref="$SANDBOX/fake_packages.list"
touch "$fake_ref"
# Even if refresh triggers without app_process, it preserves existing rich cache
ctl list-apps refresh
assert_rc 0 "$ctl_rc" "list-apps refresh exits 0"
assert_contains "$ctl_out" "com.example.test" "refresh preserves rich cache when generator unavailable"

# A generator that fails reflection prints an empty "[]" - that must not replace
# the rich cache, or the WebUI loses every name and icon.
# Stage a sandbox pkglist.jar placeholder (since bin/pkglist.jar is CI-built).
: > "$MODDIR/bin/pkglist.jar"
cat > "$MOCKBIN/app_process" <<'EOF'
#!/bin/sh
echo "called" > "${MOCK_DIR:?}/app_process_called"
printf '[]\n'
EOF
chmod 0755 "$MOCKBIN/app_process"
rm -f "$MOCK_DIR/app_process_called"
ctl list-apps refresh
assert_rc 0 "$ctl_rc" "refresh with an empty generator result exits 0"
assert_file "$MOCK_DIR/app_process_called" "list-apps actually invoked app_process with pkglist.jar"
assert_contains "$(cat "$STATE_DIR/apps_cache.json")" "com.example.test" \
  "an empty [] does not wipe the cache"

# Valid generator JSON replaces the cache and writes schema version 2
cat > "$MOCKBIN/app_process" <<'EOF'
#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--out" ]; then out="$2"; shift 2; continue; fi
  shift
done
json='[{"pkg":"com.mock.fresh","name":"Mock Fresh","icon":"","system":false,"userId":0,"userName":"Личный","isWork":false}]'
if [ -n "$out" ]; then printf '%s\n' "$json" > "$out"; fi
printf '%s\n' "$json"
EOF
chmod 0755 "$MOCKBIN/app_process"
ctl list-apps refresh
assert_rc 0 "$ctl_rc" "refresh with valid app_process JSON exits 0"
assert_contains "$(cat "$STATE_DIR/apps_cache.json")" "com.mock.fresh" "valid generator JSON updates apps cache"
assert_eq "2" "$(cat "$STATE_DIR/apps_cache.json.version" 2>/dev/null)" "apps cache writes schema version 2"
rm -f "$MOCKBIN/app_process" "$MODDIR/bin/pkglist.jar" "$MOCK_DIR/app_process_called"

# Cold start with pm fallback
rm -f "$STATE_DIR/apps_cache.json"
mock_pm="$MOCKBIN/pm"
[ -f "$mock_pm" ] && mv -f "$mock_pm" "$mock_pm.orig"
cat > "$mock_pm" <<'EOF'
#!/bin/sh
echo "package:com.fallback.one"
echo "package:com.fallback.two"
EOF
chmod 0755 "$mock_pm"

ctl list-apps
assert_rc 0 "$ctl_rc" "list-apps with pm fallback exits 0"
assert_contains "$ctl_out" "com.fallback.one" "list-apps fallback outputs package without prefix"
if [ -f "$mock_pm.orig" ]; then mv -f "$mock_pm.orig" "$mock_pm"; else rm -f "$mock_pm"; fi

# ── lint ─────────────────────────────────────────────────────────────────────
section "lint: mistakes --dry-run cannot see"

bad_conf="$SANDBOX/lint-bad.conf"
cat > "$bad_conf" <<EOF
NFQWS_BASE_ARGS="--lua-init=@\$LUA_DIR/zapret-lib.lua --lua-init=@\$LUA_DIR/zapret-antidpi.lua --blob=quic_initial:@\$BLOBS_DIR/quic_initial.bin"
NFQWS_ARGS="--filter-tcp=443 --filter-l7=tls --payload=tls_client_hello
            --lua-desync=fake:blob=undeclared_one
            --lua-desync=fake
            --lua-desync=nosuchfunction
            --lua-desync=fake:blob=quic_initial:fool=ts:strategy=1
            --lua-desync=multisplit:strategy=3"
EOF

ctl lint "$bad_conf"
assert_rc 1 "$ctl_rc" "a broken config is rejected by lint"
assert_contains "$ctl_out" "блоб «undeclared_one» не объявлен" "an undeclared blob is reported"
assert_contains "$ctl_out" "fake без blob" "fake without a blob is reported"
assert_contains "$ctl_out" "нет lua-функции «nosuchfunction»" "an unknown lua function is reported"
assert_contains "$ctl_out" "fool=ts: такой lua-функции нет" "fool must name a lua function"
assert_contains "$ctl_out" "номера strategy должны идти подряд" "strategy numbering gaps are reported"

# the shipped presets must be clean: otherwise every user sees a warning
ctl lint "$MODDIR/defaults/nfqws2.conf"
assert_rc 0 "$ctl_rc" "the default config passes lint"
assert_not_contains "$ctl_out" "error" "and has no errors"
assert_not_contains "$ctl_out" "warn" "and no warnings"

ctl lint "$MODDIR/strategies/smart.conf"
assert_rc 0 "$ctl_rc" "the smart config passes lint"

ctl lint "$MODDIR/strategies/exp2.conf"
assert_rc 0 "$ctl_rc" "exp2 strategy passes lint without malformed filter comma"

bad_pfilter_conf="$SANDBOX/lint-bad-pfilter.conf"
cat > "$bad_pfilter_conf" <<EOF
NFQWS_BASE_ARGS="--lua-init=@\$LUA_DIR/zapret-lib.lua --lua-init=@\$LUA_DIR/zapret-antidpi.lua"
NFQWS_ARGS="--filter-tcp=80,443, --payload=tls_client_hello --lua-desync=pass"
EOF
ctl lint "$bad_pfilter_conf"
assert_rc 1 "$ctl_rc" "trailing comma in --filter-tcp is rejected by lint"
assert_contains "$ctl_out" "некорректный список портов" "lint explains the malformed port list"

catchall_conf="$SANDBOX/lint-catchall.conf"
cat > "$catchall_conf" <<EOF
NFQWS_BASE_ARGS="--lua-init=@\$LUA_DIR/zapret-lib.lua --lua-init=@\$LUA_DIR/zapret-antidpi.lua"
NFQWS_ARGS="--payload=all --lua-desync=pass --new --filter-tcp=443 --filter-l7=tls --lua-desync=pass"
EOF
ctl lint "$catchall_conf"
assert_contains "$ctl_out" "делает следующие профили недостижимыми" "non-last catch-all profile warns about unreachable later profiles"

# the doctor shows the same result as a row
ctl doctor
assert_contains "$ctl_out" "конфиг без замечаний" "doctor reports a clean config"
assert_contains "$ctl_out" "hotspot_ts" "doctor reports hotspot TCP timestamp fallback status"

# ── lint-lists ───────────────────────────────────────────────────────────────
section "lint-lists: entries the engine would ignore"

cat > "$LISTS_DIR/user.list" <<'X'
example.com
*.wild.example
http://scheme.example/path
sub.example.com
dup.example.org
dup.example.org
X
printf 'example.com\n' > "$LISTS_DIR/exclude.list"

ctl lint-lists
assert_rc 1 "$ctl_rc" "list findings make the command fail"
assert_contains "$ctl_out" "«*» nfqws2 не поддерживает" "a wildcard entry is an error"
assert_contains "$ctl_out" "без схемы и пути" "a URL instead of a name is an error"
assert_contains "$ctl_out" "уже покрыт записью родительского домена" "a subdomain covered by its parent is reported"
assert_contains "$ctl_out" "дубликат" "a duplicate is reported"
assert_contains "$ctl_out" "и в user.list, и в exclude.list" "an include/exclude conflict is reported"

printf 'example.net\n' > "$LISTS_DIR/user.list"
printf 'example.org\n' > "$LISTS_DIR/exclude.list"
ctl lint-lists
assert_rc 0 "$ctl_rc" "clean lists pass"
assert_eq "" "$ctl_out" "with nothing to report"

# ── check-domain ─────────────────────────────────────────────────────────────
section "check-domain"

ctl add-domain "rutracker.org"
assert_rc 0 "$ctl_rc" "add-domain rutracker.org succeeds"

printf 'cdn.discordapp.com\n' >> "$LISTS_DIR/exclude.list"

ctl check-domain "rutracker.org"
assert_rc 0 "$ctl_rc" "check-domain finds domain in user.list"
assert_contains "$ctl_out" "FOUND" "reports FOUND"
assert_contains "$ctl_out" "user" "identifies user list"

ctl check-domain "https://www.rutracker.org/forum/viewtopic.php"
assert_rc 0 "$ctl_rc" "check-domain normalizes URL to domain"
assert_contains "$ctl_out" "FOUND" "reports FOUND for normalized URL"
assert_contains "$ctl_out" "user" "identifies user list"

ctl check-domain "sub.rutracker.org"
assert_rc 0 "$ctl_rc" "check-domain matches parent domain in list"
assert_contains "$ctl_out" "FOUND" "reports FOUND for subdomain"
assert_contains "$ctl_out" "user" "identifies user list"

ctl check-domain "cdn.discordapp.com"
assert_rc 0 "$ctl_rc" "check-domain finds domain in exclude.list"
assert_contains "$ctl_out" "exclude" "identifies exclude list"

ctl check-domain "completely-unknown-domain-xyz.net"
assert_rc 0 "$ctl_rc" "check-domain succeeds for unknown domain"
assert_contains "$ctl_out" "NOT_FOUND" "reports NOT_FOUND"

ctl check-domain "bad domain name!!!"
assert_rc 1 "$ctl_rc" "check-domain rejects invalid domain"
assert_contains "$ctl_out" "INVALID" "reports INVALID"

section "tcp16-status and record_tcp16_detection"

ctl tcp16-status
assert_rc 0 "$ctl_rc" "tcp16-status succeeds"
assert_contains "$ctl_out" "asns" "tcp16-status returns JSON with asns"

record_tcp16_detection "Hetzner_Cloud" "91.98.156.82" "16KB"
assert_file "$CONFDIR/state/tcp16_asn.txt" "tcp16_asn.txt is created"
assert_contains "$(cat "$CONFDIR/state/tcp16_asn.txt")" "24940" "Hetzner ASN is recorded"
assert_file "$CONFDIR/state/tcp16_nets.txt" "tcp16_nets.txt is created"
assert_contains "$(cat "$CONFDIR/state/tcp16_nets.txt")" "91.98.0.0/16" "prefix is recorded"
assert_file "$CONFDIR/state/tcp16_sni.txt" "tcp16_sni.txt is created"
assert_contains "$(cat "$CONFDIR/state/tcp16_sni.txt")" "24940" "SNI map contains ASN"

ctl tcp16-status
assert_rc 0 "$ctl_rc" "tcp16-status reflects recorded ASNs"
assert_contains "$ctl_out" "24940" "tcp16-status includes ASN 24940"

section "googlevideo-discovery and apex protection"

ctl googlevideo-discovery
assert_rc 0 "$ctl_rc" "googlevideo-discovery succeeds"
assert_contains "$ctl_out" "GOOGLEVIDEO_CDN" "output contains GOOGLEVIDEO_CDN"
assert_contains "$ctl_out" "googlevideo.com" "resolved host ends with googlevideo.com"

section "tg-affinity"

ctl tg-affinity
assert_rc 0 "$ctl_rc" "tg-affinity succeeds"
assert_contains "$ctl_out" "primary_media" "tg-affinity output contains primary_media"

section "system/bin/zapret2-rollback and ctl rollback"

# Kill any watcher daemons so they cannot hold service.lock or revive each other
# while this section deliberately spoils the config and tests rollback.
for _wpf in watchdog.pid netwatch.pid wlwatch.pid smartkill.pid; do
  if [ -f "$CONFDIR/state/$_wpf" ]; then
    kill "$(cat "$CONFDIR/state/$_wpf" 2>/dev/null)" 2>/dev/null || true
    rm -f "$CONFDIR/state/$_wpf"
  fi
done
grep -q '^WATCHDOG=0$' "$CONFFILE" 2>/dev/null || printf 'WATCHDOG=0\n' >> "$CONFFILE"
rm -rf "$CONFDIR/state/service.lock"
save_working_snapshot "$CONFFILE"
assert_file "$CONFDIR/state/snapshot_working/nfqws2.conf" "snapshot exists"
echo "BAD_TEST_KEY=1" >> "$CONFFILE"

rb_out=$(MODDIR="$MODDIR" sh "$MODDIR/system/bin/zapret2-rollback" 2>&1)
rb_rc=$?
rb_msg="zapret2-rollback succeeds"
if [ "$rb_rc" -ne 0 ]; then rb_msg="$rb_msg (out=$rb_out)"; fi
assert_rc 0 "$rb_rc" "$rb_msg"
assert_not_contains "$(cat "$CONFFILE")" "BAD_TEST_KEY" "zapret2-rollback restored config"
grep -v '^WATCHDOG=0$' "$CONFFILE" > "$CONFFILE.tmp" && mv -f "$CONFFILE.tmp" "$CONFFILE"

# ── catalogs ──────────────────────────────────────────────────────────────────
section "catalogs"

ctl list-catalogs
assert_rc 0 "$ctl_rc" "list-catalogs succeeds"
assert_contains "$ctl_out" "tcp_tls" "list-catalogs includes tcp_tls"
assert_contains "$ctl_out" "tcp_http" "list-catalogs includes tcp_http"

ctl get-catalog tcp_tls
assert_rc 0 "$ctl_rc" "get-catalog tcp_tls succeeds"
assert_contains "$ctl_out" "fake_default_tls" "catalog contains fake_default_tls"

ctl catalog-apply-module tcp_tls 1
assert_rc 0 "$ctl_rc" "catalog-apply-module applies module 1"
assert_contains "$ctl_out" "успешно внедрён" "catalog module reports success"

# ── replaced strategies archive & restore ────────────────────────────────────
section "replaced strategies archive"

ctl list-replaced-strategies
assert_rc 0 "$ctl_rc" "list-replaced-strategies succeeds"

rep_dir="$CONFDIR/strategies/replaced"
mkdir -p "$rep_dir"
printf 'NFQWS_ARGS="--filter-tcp=443 --payload=tls_client_hello --dpi-desync=fake"\n' > "$rep_dir/archived_test.conf"

ctl list-replaced-strategies
assert_rc 0 "$ctl_rc" "list-replaced-strategies succeeds with files"
assert_contains "$ctl_out" "archived_test" "archived strategy is listed"

ctl restore-replaced-strategy archived_test
assert_rc 0 "$ctl_rc" "restore-replaced-strategy succeeds"
assert_contains "$ctl_out" "восстановлен" "restore reports success"

ctl set-strategy default
assert_rc 0 "$ctl_rc" "set-strategy default restores config"

# ── chunked lists ─────────────────────────────────────────────────────────────
section "chunked lists"

ctl save-list-chunk-b64 user 1 2 "$(b64 'chunk1.com
')"
assert_rc 0 "$ctl_rc" "save-list-chunk-b64 chunk 1 succeeds"
assert_contains "$ctl_out" "CHUNK 1/2 OK" "chunk 1 reports pending status"

ctl save-list-chunk-b64 user 2 2 "$(b64 'chunk2.com
')"
assert_rc 0 "$ctl_rc" "save-list-chunk-b64 chunk 2 finishes assembly"
assert_contains "$ctl_out" "OK" "assembly finishes with OK"

ctl list-line-count user
assert_rc 0 "$ctl_rc" "list-line-count succeeds"
assert_eq "2" "$ctl_out" "user list has 2 lines"

ctl get-list-chunk user 1 1
assert_rc 0 "$ctl_rc" "get-list-chunk succeeds"
assert_contains "$ctl_out" "chunk1.com" "offset 1 limit 1 returns first line"

ctl save-list-chunk-b64 user 0 2 "$(b64 'bad.com
')"
assert_rc 1 "$ctl_rc" "save-list-chunk-b64 rejects chunk_idx=0"
assert_contains "$ctl_out" ">= 1" "save-list-chunk-b64 explains chunk_idx=0 rejection"

ctl save-list-chunk-b64 user 1 0 "$(b64 'bad.com
')"
assert_rc 1 "$ctl_rc" "save-list-chunk-b64 rejects total_chunks=0"
assert_contains "$ctl_out" ">= 1" "save-list-chunk-b64 explains total_chunks=0 rejection"
ctl save-list-chunk-b64 user 1 2 "$(b64 'A1')"
ctl save-list-chunk-b64 user 1 2 "$(b64 'B1')"
assert_rc 1 "$ctl_rc" "overlapping legacy upload cannot reset the original"
ctl save-list-chunk-b64 user 2 2 "$(b64 'A2')"
assert_eq A1A2 "$(cat "$LISTS_DIR/user.list")" "interleaved upload keeps one writer"
ctl save-list-chunk-b64 user 1 2 "$(b64 'old')" first
ctl save-list-chunk-b64 user 1 2 "$(b64 'new')" second
ctl save-list-chunk-b64 user 2 2 "$(b64 'er')" second
assert_rc 0 "$ctl_rc" "independent upload may finish first"
ctl save-list-chunk-b64 user 2 2 "$(b64 'er')" first
assert_rc 1 "$ctl_rc" "stale session cannot overwrite a newer list"
assert_eq newer "$(cat "$LISTS_DIR/user.list")" "newer list remains intact"
ctl upload short YQ== 8
assert_rc 1 "$ctl_rc" "short upload is rejected"
assert_no_file "$STATE_DIR/upload/short" "bad upload is discarded"
printf 'chunk1.com\nchunk2.com\n' > "$LISTS_DIR/user.list"

# ── check-domain ──────────────────────────────────────────────────────────────
section "check-domain"

ctl check-domain chunk1.com
assert_rc 0 "$ctl_rc" "check-domain succeeds for existing domain"
assert_contains "$ctl_out" "FOUND" "domain in user.list is found"
assert_contains "$ctl_out" "user" "list name is reported"

ctl check-domain non-existent-test-12345.org
assert_rc 0 "$ctl_rc" "check-domain succeeds for missing domain"
assert_contains "$ctl_out" "NOT_FOUND" "missing domain reported as NOT_FOUND"

# ── network strategy management ──────────────────────────────────────────────
section "network strategy management"

ctl current-network
assert_rc 0 "$ctl_rc" "current-network succeeds"

ctl list-net-strategies
assert_rc 0 "$ctl_rc" "list-net-strategies succeeds"

ctl clear-net-strategies
assert_rc 0 "$ctl_rc" "clear-net-strategies succeeds"
assert_contains "$ctl_out" "OK" "clear-net-strategies reports OK"

# ── single domain probe ───────────────────────────────────────────────────────
section "domain-check"

printf 'youtube.com\n' >> "$LISTS_DIR/user.list"
printf 'www.googlevideo.com\n' >> "$LISTS_DIR/exclude.list"
printf '203.0.113.0/24\n' >> "$LISTS_DIR/ipset.list"
printf 'nothing-else.org\n' > "$LISTS_DIR/roblox.list"
printf '#!/bin/sh\necho "PING $4 (203.0.113.7) 56(84) bytes of data."\n' > "$MOCKBIN/ping"
printf '#!/bin/sh\nexit 0\n' > "$MOCKBIN/curl"
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
ctl domain-check 'https://M.YouTube.com/watch?v=1'
assert_rc 0 "$ctl_rc" "domain-check runs"
assert_contains "$ctl_out" "$(printf 'LIST\tuser.list\thost\tyoutube.com')" "a subdomain is found by its parent entry, as nfqws2 matches it"
assert_contains "$ctl_out" "$(printf 'IP\t203.0.113.7')" "the resolved IP is reported"
assert_contains "$ctl_out" "$(printf 'LIST\tipset.list\tipset\t203.0.113.0/24')" "and matched against the ipset subnets"
assert_match "$ctl_out" "R	[123]	ok" "the site is opened through the bypass"
assert_contains "$ctl_out" "done" "the output ends with done"
ctl domain-check www.googlevideo.com
assert_contains "$ctl_out" "$(printf 'LIST\texclude.list\texclude')" "an exclusion is reported as such"
printf '^exact.example\n' >> "$LISTS_DIR/user.list"
ctl domain-check exact.example
assert_contains "$ctl_out" "$(printf 'LIST\tuser.list\thost\t^exact.example')" "a ^entry (nfqws-menu lists) matches the domain itself"
ctl domain-check sub.exact.example
assert_not_contains "$ctl_out" "^exact.example" "but not its subdomains, as nfqws2 matches it"
ctl domain-check 'bad host'
assert_rc 1 "$ctl_rc" "a malformed domain is refused"
rm -f "$MOCKBIN/ping" "$MOCKBIN/curl"

# ── share ────────────────────────────────────────────────────────────────────
section "share"
printf '#!/bin/sh\necho "$*" >> "$MOCK_DIR/am.log"\ncase "$*" in *start*) ;; esac\n' > "$MOCKBIN/am"
chmod 0755 "$MOCKBIN/am"; : > "$MOCK_DIR/am.log"
[ -f "$MOCKBIN/content" ] && mv -f "$MOCKBIN/content" "$MOCKBIN/content.orig"
printf '#!/bin/sh\necho "$*" >> "$MOCK_DIR/content.log"\ncase "$*" in *scan_file*) [ -f "$MOCK_DIR/noscan" ] || echo "Result: Bundle[{android.intent.extra.STREAM=content://media/external_primary/file/42}]" ;; esac\n' > "$MOCKBIN/content"
chmod 0755 "$MOCKBIN/content"; : > "$MOCK_DIR/content.log"
# su unable to switch uid (default): am runs as root fallback
printf '#!/bin/sh\nexit 1\n' > "$MOCKBIN/su"; chmod 0755 "$MOCKBIN/su"
EXP_OLD2="${NFQWS_BACKUP_DIR:-}"; export NFQWS_BACKUP_DIR="$SANDBOX/shared"
ctl share file "$CONFFILE"
assert_rc 0 "$ctl_rc" "the config is shared as a file"
assert_eq "$(cat "$CONFFILE")" "$(cat "$SANDBOX/shared/.share/nfqws2.conf" 2>/dev/null)" "a copy goes to shared storage: apps cannot read /data/adb"
assert_contains "$(cat "$MOCK_DIR/content.log")" "--method scan_file --arg $SANDBOX/shared/.share/nfqws2.conf" "MediaStore scans the copy at once"
assert_match "$(cat "$MOCK_DIR/am.log")" "SEND --user 0 -d content://media/external_primary/file/42 -t text/plain" "and the link it answers with is shared, as plain text"
assert_not_contains "$(cat "$MOCK_DIR/am.log")" "file://" "no file:// link: other apps (Telegram, ChatGPT, Quick Share) cannot read it"
assert_contains "$(cat "$LOG_DIR/service.log")" "поделиться: nfqws2.conf — content://media/external_primary/file/42 (scan, от root)" "which link was shared goes to the log"
# Android rejects root Uri permission grants — am runs as shell (uid 2000)
printf '#!/bin/sh\n[ "$1" = 2000 ] && [ "$2" = -c ] || exit 1\n[ "$3" = "id -u" ] && { echo 2000; exit 0; }\necho "$3" >> "$MOCK_DIR/su.log"; eval "$3"\n' > "$MOCKBIN/su"
: > "$MOCK_DIR/am.log"; : > "$MOCK_DIR/su.log"
ctl share file "$CONFFILE"
assert_rc 0 "$ctl_rc" "shared through shell"
assert_contains "$(cat "$MOCK_DIR/su.log")" "'am' 'start' '-a' 'android.intent.action.SEND'" "am runs as shell: root's Uri grants are dropped by Android"
assert_match "$(cat "$MOCK_DIR/am.log")" "SEND --user 0 -d content://media/external_primary/file/42 -t text/plain .*SUBJECT nfqws2.conf .*-f 0x10000001" "with the same arguments"
assert_contains "$(tail -n 1 "$LOG_DIR/service.log")" "(scan, от shell)" "the log says who shared it"
printf '#!/bin/sh\necho "$*" >> "$MOCK_DIR/am.log"\nif [ -n "$AS_SHELL" ]; then echo "java.lang.SecurityException: UID 2000 does not have permission"; else echo "Starting: Intent"; fi\n' > "$MOCKBIN/am"
sed 's|eval "$3"|export AS_SHELL=1; eval "$3"|' "$MOCKBIN/su" > "$MOCKBIN/su.tmp" && mv -f "$MOCKBIN/su.tmp" "$MOCKBIN/su" && chmod 0755 "$MOCKBIN/su"
: > "$MOCK_DIR/am.log"
ctl share file "$CONFFILE"
assert_rc 0 "$ctl_rc" "shell refused — tried again as root"
assert_eq "2" "$(grep -c SEND "$MOCK_DIR/am.log")" "twice"
assert_contains "$(cat "$LOG_DIR/service.log")" "am от shell: java.lang.SecurityException" "and the refusal is logged"
printf '#!/bin/sh\necho "$*" >> "$MOCK_DIR/am.log"; echo "Starting: Intent"\n' > "$MOCKBIN/am"
printf '#!/bin/sh\nexit 1\n' > "$MOCKBIN/su"
# Fallback to DocumentsProvider Uri when scan_file and MediaStore are unavailable
touch "$MOCK_DIR/noscan"; : > "$MOCK_DIR/am.log"
mkdir -p "$SANDBOX/sd"
echo "a	b" > "$SANDBOX/sd/learn.tsv"
ctl share-saved "$SANDBOX/sd/learn.tsv"
assert_rc 1 "$ctl_rc" "share-saved takes only files in shared storage"
ctl share-saved /storage/emulated/0/Download/../../../etc/passwd
assert_rc 1 "$ctl_rc" "and no path that climbs out of it"
# share_uri fallbacks: MediaStore query by path, then DocumentsProvider Uri
sed -n '/^share_uri() {/,/^}/p' "$MODDIR/lib/ctl/core.sh" > "$SANDBOX/share_uri.sh"
printf '#!/bin/sh\ncase "$*" in *query*) echo "Row: 0 _id=7" ;; esac\n' > "$MOCKBIN/content"
uri=$(sh -c '. "$1"; share_uri /storage/emulated/0/Download/nfqws2/learn-wifi.tsv text/plain' _ "$SANDBOX/share_uri.sh")
assert_eq "content://media/external/file/7	query" "$uri" "no answer from scan_file: the file is looked up in MediaStore by its path"
printf '#!/bin/sh\ntrue\n' > "$MOCKBIN/content"
uri=$(sh -c '. "$1"; share_uri /storage/emulated/0/Download/nfqws2/learn-wifi.tsv text/plain' _ "$SANDBOX/share_uri.sh")
assert_eq "content://com.android.externalstorage.documents/document/primary%3ADownload%2Fnfqws2%2Flearn-wifi.tsv	documents" "$uri" "MediaStore silent: a DocumentsProvider link to the same file"
rm -f "$MOCK_DIR/noscan"
if [ -f "$MOCKBIN/content.orig" ]; then mv -f "$MOCKBIN/content.orig" "$MOCKBIN/content"; else rm -f "$MOCKBIN/content"; fi
if [ -n "$EXP_OLD2" ]; then NFQWS_BACKUP_DIR="$EXP_OLD2"; else unset NFQWS_BACKUP_DIR; fi
ctl share text "$CONFFILE"
assert_contains "$(cat "$MOCK_DIR/am.log")" "android.intent.extra.TEXT" "or as text"
ctl share file /etc/passwd
assert_rc 1 "$ctl_rc" "an external path is refused"
ctl share file "$CONFFILE/../../../etc/passwd"
assert_rc 1 "$ctl_rc" "a climbing path is refused"

section "stealth command"
ctl stealth
assert_rc 0 "$ctl_rc" "stealth command exits 0"
assert_contains "$ctl_out" "stealth:" "stealth command reports mode"

section "Telegram over Cloudflare: the domain list updates itself"
cp -f "$REPO_DIR/lists/telegram_ws.list" "$LISTS_DIR/telegram_ws.list"
echo mobile-25001 > "$SMART_NET_FILE"
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
o=""; u=""; for a; do [ "$p" = "-o" ] && o="$a"; case "$a" in http*) u="$a" ;; esac; p="$a"; done
case "$u" in
  *Flowseal*) printf 'virkgj.com\nzaftuzsftqdq.com\n' > "$o" ;;
  *spatiumstas*) printf '# new\nabcdefg.com\n' > "$o" ;;
  *) exit 22 ;;
esac
X
chmod 0755 "$MOCKBIN/curl"
before=$(grep -c . "$LISTS_DIR/telegram_ws.list")
ctl tgws-update
assert_rc 0 "$ctl_rc" "an update runs"
assert_eq "1" "$ctl_out" "the names are decoded (virkgj.com is pclead.co.uk, already there): one new"
assert_contains "$(cat "$LISTS_DIR/telegram_ws.list")" "tuvwxyz.co.uk" "the new one is added (abcdefg.com shifted back by its 7 letters)"
assert_eq "$((before + 1))" "$(grep -c . "$LISTS_DIR/telegram_ws.list")" "the known ones are not added twice"
assert_contains "$(cat "$LISTS_DIR/telegram_ws.list")" "pclead.co.uk" "and the old ones stay"
assert_file "$STATE_DIR/tgws_updated" "the time of the update is kept: once a day"
ctl tgws-update
assert_eq "0" "$ctl_out" "nothing new the second time"
rm -f "$MOCKBIN/curl" "$STATE_DIR/tgws_updated"

section "catalog-apply-module preserves quotes, mtproto_initial, and injects lua-init"
for preset in default circular alt alt11 exp2 hardcorp74 rostelecom; do
  tls_idx=$(awk '!/^[[:space:]]*(#|$)/ { idx++; if ($0 ~ /--lua-desync=hostfakesplit_multi(:| |$)/) { print idx; exit } }' "$REPO_DIR/strategy-catalogs/tcp_tls.list")
  http_idx=$(awk '!/^[[:space:]]*(#|$)/ { idx++; if ($0 ~ /--lua-desync=http_aggressive(:| |$)/) { print idx; exit } }' "$REPO_DIR/strategy-catalogs/tcp_http.list")
  ctl set-strategy "$preset" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test: switch to $preset"
  ctl catalog-apply-module tcp_tls "$tls_idx" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test ($preset): apply tcp_tls #$tls_idx (hostfakesplit_multi)"
  sh -n "$CONFFILE" 2>/dev/null
  assert_rc 0 $? "catalog test ($preset): valid shell quotes after tcp_tls"
  assert_contains "$(cat "$CONFFILE")" "zapret-multishake.lua" "catalog test ($preset): auto-injected zapret-multishake.lua"
  if [ "$preset" = "hardcorp74" ]; then
    assert_contains "$(cat "$CONFFILE")" "--payload=tls_client_hello,mtproto_initial" "catalog test ($preset): preserved mtproto_initial suffix"
  fi
  ctl lint >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test ($preset): lint passes after tcp_tls"
  ctl catalog-apply-module tcp_http "$http_idx" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test ($preset): apply tcp_http #$http_idx (http_aggressive)"
  sh -n "$CONFFILE" 2>/dev/null
  assert_rc 0 $? "catalog test ($preset): valid shell quotes after tcp_http"
  assert_contains "$(cat "$CONFFILE")" "custom_funcs.lua" "catalog test ($preset): auto-injected custom_funcs.lua"
  if [ "$preset" = "alt11" ]; then
    assert_contains "$(cat "$CONFFILE")" "--payload=tls_client_hello" "catalog test (alt11): preserved TLS block after HTTP-first replacement"
  fi
  ctl lint >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test ($preset): lint passes after tcp_http"
  ctl dry-run >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog test ($preset): dry-run passes"
done
ctl set-strategy default >/dev/null 2>&1

section "bench-strategies rejects invalid domain before snapshotting or restarting service"
rm -f "$STATE_DIR/probe.pid" "$STATE_DIR/bench_orig."*
: > "$SERVICE_LOG"
ctl bench-strategies 'bad..domain!!'
assert_rc 1 "$ctl_rc" "bench-strategies rejects invalid domain"
assert_contains "$ctl_out" "Некорректный домен" "explains invalid domain"
assert_no_file "$STATE_DIR/probe.pid" "does not leave probe.pid on early rejection"
assert_not_contains "$(cat "$SERVICE_LOG" 2>/dev/null)" "Restarting nfqws2" "does not trigger service restart"

section "Wave 2-4 ctl regressions (catalog blobs, smart guard, upms 32-bit, smart-reset last line, clear-logs truncate, setup_probe_app_rule)"

# 1. smart.conf must not be overwritten by catalog-apply-module
ctl set-strategy smart >/dev/null 2>&1
ctl catalog-apply-module tcp_tls 1 >/dev/null 2>&1
assert_rc 1 "$ctl_rc" "catalog-apply-module refuses smart.conf"

# 2. non-default strategy auto-injects referenced --blob=...
ctl set-strategy alt >/dev/null 2>&1
blob_idx=$(awk -F'\t' '$2 ~ /:blob=tls_clienthello_4pda_to(:|$)/ { print $1; exit }' "$REPO_DIR/strategy-catalogs/tcp_tls.list")
if [ -n "$blob_idx" ]; then
  ctl catalog-apply-module tcp_tls "$blob_idx" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "catalog-apply-module injects missing --blob= on alt (module #$blob_idx)"
  assert_contains "$(cat "$CONFFILE")" "--blob=tls_clienthello_4pda_to:@\$BLOBS_DIR/tls_clienthello_4pda_to.bin" "blob definition added to NFQWS_BASE_ARGS"
  ctl dry-run >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "dry-run succeeds after blob auto-injection"
fi

# 3. Large uptime delta (> 2^31-1 ms) must not wrap negative or clamp to 0 in json-status
ctl set-strategy default >/dev/null 2>&1
svc start >/dev/null 2>&1
rm -f "$STATE_DIR/started_cs"
printf '1\n' > "$STATE_DIR/started_at"
ctl json-status
assert_rc 0 "$ctl_rc" "json-status succeeds for huge started_at delta"
big_upms=$(printf '%s' "$ctl_out" | sed -n 's/.*"uptime_ms":\([0-9]*\).*/\1/p')
assert_match "$big_upms" '^[0-9]{12,}$' "uptime_ms stays large positive integer without 32-bit overflow ($big_upms)"

# 4. setup_probe_app_rule verifies live iptables rule even if PROBE_APP_RULE was previously cached
printf 'com.termux\n' > "$CONFDIR/apps.list"
ctl set APP_MODE include >/dev/null 2>&1
svc firewall_apply >/dev/null 2>&1
load_common >/dev/null 2>&1
APP_MODE=include
awk '/^setup_probe_app_rule\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" > "$SANDBOX/probe_rule.sh"
awk '/^cleanup_probe_app_rule\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/probe_rule.sh"
. "$SANDBOX/probe_rule.sh"
PROBE_APP_RULE="-m owner --uid-owner 0 -j CONNMARK --set-xmark $MARK_INCLUDE"
setup_probe_app_rule
assert_contains "$(iptables -w -t mangle -S "$IPT_GROUP_APP" 2>/dev/null)" "--uid-owner 0" "setup_probe_app_rule inserts missing UID 0 rule even when PROBE_APP_RULE is pre-set"
cleanup_probe_app_rule
ctl set APP_MODE off >/dev/null 2>&1
svc stop >/dev/null 2>&1

# 5. smart-reset on single remaining network removes it even when grep -v exits 1 on empty result
mkdir -p "$CONFDIR/smart"
printf 'wifi-999\tOnlyNet\n' > "$CONFDIR/smart/nets.tsv"
printf '#v4 slot\thost\tcur\tok\terr\tcool\tseen\tflags\n' > "$CONFDIR/smart/wifi-999.tsv"
ctl smart-reset wifi-999 >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "smart-reset deletes single/last line in nets.tsv cleanly"
assert_no_file "$CONFDIR/smart/wifi-999.tsv" "network tsv file is removed"
assert_not_contains "$(cat "$CONFDIR/smart/nets.tsv" 2>/dev/null || true)" "wifi-999" "last network removed from nets.tsv"

# 6. clear-logs truncates existing debug/auto logs in place instead of unlinking open FDs
printf 'debug entry\n' > "$LOG_DIR/nfqws2-debug.log"
printf 'auto entry\n' > "$LOG_DIR/auto.log"
ctl clear-logs >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "clear-logs exits 0"
assert_file "$LOG_DIR/nfqws2-debug.log" "nfqws2-debug.log stays present (truncated in place)"
assert_eq "0" "$(wc -c < "$LOG_DIR/nfqws2-debug.log" | tr -d ' ')" "nfqws2-debug.log truncated to 0 bytes"
assert_file "$LOG_DIR/auto.log" "auto.log stays present (truncated in place)"
assert_eq "0" "$(wc -c < "$LOG_DIR/auto.log" | tr -d ' ')" "auto.log truncated to 0 bytes"

section "Flowseal strategies validate, preserve wssize_fixer order, and lint clean"
for s in youtube_ws youtube_ws2 universal_v13 alt alt4 alt7 alt9 alt11 alt13 alt14 exp fake_tls_auto_alt fake_tls_auto_alt3 fake-tls-auto-alt4 circular exp1 exp2 exp3 exp4 general; do
  ctl set-strategy "$s" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "switch to $s succeeds"
  sh -n "$CONFFILE" 2>/dev/null
  assert_rc 0 $? "$s parses cleanly under sh -n"
  ctl dry-run >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "dry-run passes for $s"
  ctl lint >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "lint passes for $s"
  if [ "$s" = general ]; then
    load_common >/dev/null 2>&1
    load_conf >/dev/null 2>&1
    general_args=$(_startup_args)
    assert_contains "$general_args" "--filter-udp=443 --filter-l7=quic" "general limits UDP 443 to QUIC"
    assert_contains "$general_args" "--filter-udp=19294-19344,50000-50100 --filter-l7=discord,stun --payload=discord_ip_discovery,stun" \
      "general keeps Discord and STUN separate from QUIC"
    assert_not_contains "$general_args" "--filter-tcp=80,443,8443" "general keeps 8443 out of the catch-all TCP profile"
    assert_contains "$general_args" "--filter-tcp=8443 --filter-l7=http,tls --ipset=$LISTS_DIR/ipset.list --ipset-ip=0.0.0.0 --hostlist-exclude=$LISTS_DIR/exclude.list --ipset-exclude=$LISTS_DIR/ipset_exclude.list" \
      "general keeps both exclusions on the IP-based 8443 profile"
  fi
done
for yw in youtube_ws youtube_ws2; do
  ctl set-strategy "$yw" >/dev/null 2>&1
  assert_rc 0 "$ctl_rc" "select $yw for startup argument checks"
  load_common >/dev/null 2>&1
  load_conf >/dev/null 2>&1
  yw_args=$(_startup_args)
  assert_contains "$yw_args" "--in-range=x --out-range=a --payload=all --payload=all --lua-desync=wssize_first_retry --lua-desync=wssize_fixer:wsize=1:scale=1 --payload=tls_client_hello" \
    "$yw resets stat ranges and runs retry then the built-in fixer before TLS actions"
  assert_not_contains "$yw_args" "wssize-compensate.lua" "$yw does not load the legacy helper"
  assert_not_contains "$yw_args" "--lua-desync=wssize_compensate" "$yw avoids double window compensation"
  assert_not_contains "$yw_args" "--lua-desync=wssize:" "$yw avoids a second window rewrite"
done
ctl reset-lists >/dev/null 2>&1
cp -f "$REPO_DIR/defaults/lists/auto.list" "$LISTS_DIR/auto.list"
ctl lint-lists >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "lint-lists passes on updated lists"
ctl set-strategy default >/dev/null 2>&1

# 7. Deleting the active imported strategy falls back cleanly to default
mkdir -p "$IMPORTS_DIR"
cp -f "$MODDIR/defaults/nfqws2.conf" "$IMPORTS_DIR/testimp.conf"
ctl set-strategy "imp:testimp" >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "switch to imp:testimp succeeds"
ctl delete-import testimp >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "delete-import on active import succeeds"
ctl get-strategy
assert_eq "default" "$ctl_out" "deleting active imported strategy resets active strategy to default"

# 8. probe-cancel removes persistent probe_app_rule state file
mkdir -p "$STATE_DIR"
printf '%s\n' "-m owner --uid-owner 0 -j CONNMARK --set-xmark 0x40000000" > "$STATE_DIR/probe_app_rule"
ctl probe-cancel >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "probe-cancel succeeds"
assert_no_file "$STATE_DIR/probe_app_rule" "probe-cancel cleans persisted probe_app_rule state"

section "TSPU diagnostics: DoH IP resolution, SNI vs IP-drop, GGC origin, probe-stability"

# Extract resolve/discriminator helpers without executing main case
awk '/^is_public_ipv4\(\)/,/^is_block_notice\(\)/' "$MODDIR/lib/ctl/probe.sh" | sed '/^is_block_notice\(\)/d' > "$SANDBOX/disc_helpers.sh"
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
echo "PING host (198.18.0.5) 56(84) bytes of data."
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  *dns.google/resolve*)
    echo '{"Status":0,"Answer":[{"name":"blocked.example.","type":1,"data":"104.21.5.7"}]}'
    exit 0 ;;
  *www.iana.org:443:104.21.5.7*)
    [ -f "$MOCK_DIR/force_ipdrop" ] && exit 28
    exit 60 ;;
  *https://www.iana.org/*)
    exit 0 ;;
esac
exit 0
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"

# 1. resolve_real_ipv4 bypasses Fake-IP 198.18.0.5 via DoH
rip=$(sh -c '. "$0"; resolve_real_ipv4 blocked.example "$1"' "$SANDBOX/disc_helpers.sh" "$MOCKBIN/curl")
assert_eq "104.21.5.7" "$rip" "resolve_real_ipv4 ignores Fake-IP and extracts DoH IPv4"
assert_rc 1 "$(sh -c '. "$0"; is_public_ipv4 195.82.146.214' "$SANDBOX/disc_helpers.sh"; echo $?)" "RKN stub IP is rejected"
assert_rc 1 "$(sh -c '. "$0"; is_public_ipv4 198.19.1.1' "$SANDBOX/disc_helpers.sh"; echo $?)" "Fake-IP 198.19.x is rejected"

# 2. probe_ip_vs_sni detects sni_filter (curl rc 60) vs ip_drop (curl rc 28)
rm -f "$MOCK_DIR/force_ipdrop"
d_sni=$(sh -c '. "$0"; probe_ip_vs_sni blocked.example curl "$1"' "$SANDBOX/disc_helpers.sh" "$MOCKBIN/curl")
assert_eq "sni_filter" "$d_sni" "probe_ip_vs_sni identifies sni_filter when neutral SNI answers rc=60"
touch "$MOCK_DIR/force_ipdrop"
d_ip=$(sh -c '. "$0"; probe_ip_vs_sni blocked.example curl "$1"' "$SANDBOX/disc_helpers.sh" "$MOCKBIN/curl")
assert_eq "ip_drop" "$d_ip" "probe_ip_vs_sni identifies ip_drop when neutral SNI times out while control is open"

section "probe_attempt: a redirect to another site is a stub"

# The real host never speaks and something else answers in its place — that is a
# stub, not a working site. Same host, or a subdomain in either direction, is
# ordinary navigation and must stay ok.
mkdir -p "$SANDBOX/pa_state" "$SANDBOX/pa_lists"
awk '/^is_block_notice\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" > "$SANDBOX/pa_helpers.sh"
awk '/^_redirect_allowed\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/pa_helpers.sh"
awk '/^_probe_tls_curl\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/pa_helpers.sh"
awk '/^probe_attempt\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/pa_helpers.sh"
cat >> "$SANDBOX/pa_helpers.sh" <<'X'
resolve_probe_target() { printf '%s' "$1"; }
uptime_cs() { echo 0; }
uptime_diff_ms() { echo 0; }
rand_hex() { echo x; }
detect_pq_curve() { PROBE_PQ_CURVE=""; PROBE_PQ_CHECKED=1; }
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "${MOCK_PA:-}" in
  foreign)
    printf '\nREDIRECT_URL:https://stub.example/\nEFFECTIVE_URL:https://stub.example/\nHTTP_CODE:200\n'
    exit 0 ;;
  cc_mismatch)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://evil.co.uk/\nHTTP_CODE:200\n'
    exit 0 ;;
  sibling)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://id.vk.ru/\nHTTP_CODE:200\n'
    exit 0 ;;
  exc_youtu)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://www.youtube.com/\nHTTP_CODE:200\n'
    exit 0 ;;
  exc_dzen)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://sso.passport.yandex.ru/\nHTTP_CODE:200\n'
    exit 0 ;;
  sub_12k)
    body=""
    for a; do case "$prev" in -o) body="$a" ;; esac; prev="$a"; done
    [ -n "$body" ] && dd if=/dev/zero bs=1024 count=2 of="$body" 2>/dev/null
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:\nHTTP_CODE:000\nRecv failure: connection reset\n'
    exit 56 ;;
  win_16k)
    body=""
    for a; do case "$prev" in -o) body="$a" ;; esac; prev="$a"; done
    [ -n "$body" ] && dd if=/dev/zero bs=1024 count=14 of="$body" 2>/dev/null
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:\nHTTP_CODE:000\n'
    exit 28 ;;
  win_26k)
    body=""
    for a; do case "$prev" in -o) body="$a" ;; esac; prev="$a"; done
    [ -n "$body" ] && dd if=/dev/zero bs=1024 count=26 of="$body" 2>/dev/null
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:\nHTTP_CODE:000\n'
    exit 18 ;;
  tls_block)
    printf 'curl: (35) error:1409442E:SSL routines:ssl3_read_bytes:tlsv1 alert protocol version\n'
    exit 35 ;;
  peer_incompat)
    printf 'curl: (35) error:14094410:SSL routines:ssl3_read_bytes:no shared cipher\n'
    exit 35 ;;
  mtls_cert)
    printf 'curl: (35) error:1409445C:SSL routines:ssl3_read_bytes:tlsv13 alert certificate required\n'
    exit 35 ;;
  sni_alert)
    printf 'curl: (35) error:14094458:SSL routines:ssl3_read_bytes:tlsv1 alert unrecognized_name\n'
    exit 35 ;;
  spoof_decode)
    printf 'curl: (35) error:1408F10B:SSL routines:ssl3_get_record:oversized record\n'
    exit 35 ;;
  nav_flags)
    case "$*" in
      *-sS*Sec-Fetch-Dest:\ document*)
        printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://www.example.com/\nHTTP_CODE:200\n'
        exit 0 ;;
      *)
        printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://www.example.com/\nHTTP_CODE:403\n'
        exit 22 ;;
    esac ;;
  *)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://www.example.com/\nHTTP_CODE:200\n'
    exit 0 ;;
esac
X
chmod 0755 "$MOCKBIN/curl"
pa_run() { STATE_DIR="$SANDBOX/pa_state" LISTS_DIR="$SANDBOX/pa_lists" sh -c '. "$1"; probe_attempt curl "$2" "${3:-example.com}" "${4:-1}"' _ "$SANDBOX/pa_helpers.sh" "$MOCKBIN/curl" "${1:-example.com}" "${2:-1}"; }

MOCK_PA=same; export MOCK_PA
assert_eq "ok 0" "$(pa_run example.com 1)" "a redirect within the same site stays ok"
MOCK_PA=foreign
assert_eq "fail foreign_redir" "$(pa_run example.com 1)" "a redirect to another site is reported as a stub"
MOCK_PA=cc_mismatch
assert_eq "fail foreign_redir" "$(pa_run a.co.uk 1)" "unrelated ccSLD domains do not match as same site"
MOCK_PA=sibling
assert_eq "ok 0" "$(pa_run m.vk.ru 3)" "sibling subdomains of a parent site stay ok"
MOCK_PA=exc_youtu
assert_eq "ok 0" "$(pa_run youtu.be 3)" "declared cross-domain exception youtu.be -> youtube.com stays ok"
MOCK_PA=exc_dzen
assert_eq "ok 0" "$(pa_run dzen.ru 3)" "declared exception dzen.ru -> sso.passport.yandex.ru stays ok"
MOCK_PA=sub_12k
assert_eq "fail tls_rst" "$(pa_run example.com 3)" "partial read under 12 KB is not classified as TCP16 freeze"
MOCK_PA=win_16k
assert_eq "fail freeze" "$(pa_run example.com 3)" "transfer stall in 12..18 KB is classified as freeze"
MOCK_PA=win_26k
assert_eq "fail late_freeze" "$(pa_run example.com 3)" "transfer stall in 18..36 KB is classified as late_freeze"
MOCK_PA=tls_block
assert_eq "fail tls_block" "$(pa_run example.com 3)" "protocol version rejection maps to tls_block"
MOCK_PA=peer_incompat
assert_eq "fail peer_incompat" "$(pa_run example.com 3)" "no shared cipher maps to peer_incompat"
MOCK_PA=mtls_cert
assert_eq "fail mtls_required" "$(pa_run push.example 3)" "alert certificate required maps to mtls_required"
MOCK_PA=sni_alert
assert_eq "fail tls_alert" "$(pa_run sni.example 3)" "unrecognized_name stays classified as tls_alert"
MOCK_PA=spoof_decode
assert_eq "fail tls_spoof" "$(pa_run spoof.example 3)" "oversized record framing error maps to tls_spoof"
MOCK_PA=nav_flags
assert_match "$(pa_run example.com 3)" "^ok " "probe_attempt passes -sS and browser navigation headers"
unset MOCK_PA

# 3. domain-check integrates REAL_IP + DISC on all-drop failure
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  *dns.google/resolve*)
    echo '{"Status":0,"Answer":[{"name":"blocked.example.","type":1,"data":"104.21.5.7"}]}'
    exit 0 ;;
  *www.iana.org:443:104.21.5.7*)
    exit 28 ;;
  *https://www.iana.org/*)
    exit 0 ;;
  *)
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://blocked.example/\nHTTP_CODE:000\nSSL connection timeout'
    exit 28 ;;
esac
X
chmod 0755 "$MOCKBIN/curl"
ctl domain-check blocked.example
assert_rc 0 "$ctl_rc" "domain-check succeeds even when host drops"
assert_contains "$ctl_out" "$(printf 'REAL_IP\t104.21.5.7')" "domain-check reports real DoH IP alongside Fake-IP"
assert_contains "$ctl_out" "$(printf 'DISC\tip_drop')" "domain-check emits DISC ip_drop when neutral SNI times out"

# 4. googlevideo-discovery emits GOOGLEVIDEO_ORIGIN (google vs isp_cache)
printf 'rr1---sn-h0jelne7.googlevideo.com\n' > "$GOOGLEVIDEO_CACHE_FILE"
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
if [ -f "$MOCK_DIR/gv_cache" ]; then
  echo "PING rr1 (93.184.216.34) 56(84) bytes of data."
else
  echo "PING rr1 (142.250.74.14) 56(84) bytes of data."
fi
X
chmod 0755 "$MOCKBIN/ping"
rm -f "$MOCK_DIR/gv_cache"
ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_CDN\trr1---sn-h0jelne7.googlevideo.com')" "GOOGLEVIDEO_CDN line stays unchanged"
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_ORIGIN\t142.250.74.14\tgoogle')" "Google ASN prefix classifies as google"
touch "$MOCK_DIR/gv_cache"
ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_ORIGIN\t93.184.216.34\tisp_cache')" "Non-Google CDN IP classifies as isp_cache"
rm -f "$MOCK_DIR/gv_cache" "$GOOGLEVIDEO_CACHE_FILE"

# 5. probe-stability: domain rejection, clean run, adaptive degradation run
ctl probe-stability 'bad host!' 10
assert_rc 1 "$ctl_rc" "probe-stability rejects malformed domain"
assert_no_file "$STATE_DIR/probe.pid" "probe-stability leaves no pidfile on invalid domain"

cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
n=$(cat "$MOCK_DIR/stab.n" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$n" > "$MOCK_DIR/stab.n"
if [ -f "$MOCK_DIR/stab_adapt" ] && [ "$n" -gt 12 ]; then
  printf '000\t0\t3.500\n'
  exit 28
fi
printf '204\t0\t0.025\n'
exit 0
X
chmod 0755 "$MOCKBIN/curl"

rm -f "$MOCK_DIR/stab.n" "$MOCK_DIR/stab_adapt"
PROBE_STAB_SLEEP=0 ctl probe-stability youtube.com 30
assert_rc 0 "$ctl_rc" "probe-stability clean 30s run exits 0"
assert_contains "$ctl_out" "$(printf 'STAB_WIN\t1-10\t10\t0')" "first 10s window records 10/0"
assert_contains "$ctl_out" "$(printf 'STAB_WIN\t21-30\t10\t0')" "third 10s window records 10/0"
assert_contains "$ctl_out" "$(printf 'STAB_DONE\tclean\t30\t0\t0')" "all-ok run produces clean verdict"
assert_no_file "$STATE_DIR/probe.pid" "probe.pid is cleaned after completion"

rm -f "$MOCK_DIR/stab.n"
touch "$MOCK_DIR/stab_adapt"
PROBE_STAB_SLEEP=0 ctl probe-stability youtube.com 30
assert_rc 0 "$ctl_rc" "probe-stability adaptive 30s run exits 0"
assert_contains "$ctl_out" "$(printf 'STAB_WIN\t1-10\t10\t0')" "adaptive window 1 stays clean"
assert_contains "$ctl_out" "$(printf 'STAB_WIN\t11-20\t2\t8')" "adaptive window 2 catches degradation from tick 13"
assert_contains "$ctl_out" "$(printf 'STAB_DONE\tadaptive\t12\t18\t13')" "adaptive verdict pinpoints first fail at 13s"
assert_no_file "$STATE_DIR/probe.pid" "probe.pid cleaned on adaptive verdict"

rm -f "$MOCK_DIR/stab.n" "$MOCK_DIR/stab_adapt" "$MOCK_DIR/force_ipdrop"
cp "$TESTS_DIR/lib/mock/curl" "$MOCKBIN/curl"
rm -f "$MOCKBIN/ping"

section "diagnostic measurement boundaries"
probe_fixture=$(
  . "$MODDIR/lib/ctl/probe.sh"
  STATE_DIR="$SANDBOX/diag"
  LISTS_DIR="$STATE_DIR"
  mkdir -p "$STATE_DIR"
  TG_AFFINITY_FILE="$STATE_DIR/affinity.json"
  printf 'DC2|192.0.2.2|443\nDC4|192.0.2.4|443\n' > "$LISTS_DIR/probe_tg.list"
  printf 'test|192.0.2.3||\n' > "$LISTS_DIR/probe_dns.list"
  cat > "$STATE_DIR/mocktool" <<'TOOL'
#!/bin/sh
case "$*" in
  '--help all') echo '--next --http1.1 --http2 --http3-only --curves' ;;
  *--curves*timeout*) echo timeout; exit 28 ;;
  *--curves*) exit 59 ;;
  native|timeout) echo native ;;
  '--help') echo 'Short help' ;;
  '--version') echo 'Features: HTTP2 SSL' ;;
  *speed_download*) echo '404 25 500' ;;
  *time_connect*) echo 0.000; exit 28 ;;
  *) exit 1 ;;
esac
TOOL
  chmod +x "$STATE_DIR/mocktool"
  probe_tool() { echo "curl $STATE_DIR/mocktool"; }
  json_str() { printf '%s' "$1"; }
  _probe_curl_caps "$STATE_DIR/mocktool"
  echo "caps=$PROBE_NEXT,$PROBE_H1,$PROBE_H2,$PROBE_H3,$PROBE_CURVES"
  PROBE_NO_PQ=0
  detect_pq_curve "$STATE_DIR/mocktool"
  echo "curve=$(_probe_tls_curl "$STATE_DIR/mocktool" native)"
  echo "network=$(_probe_tls_curl "$STATE_DIR/mocktool" timeout)"
  cmd_probe_tg
  cat "$TG_AFFINITY_FILE"
  _dns_probe_row() {
    printf '0\tmock\t192.0.2.3\tok\tanswered\t192.0.2.1\ttimeout\t-\ttimeout\t-\tok\t192.0.2.1\t192.0.2.2\t192.0.2.3\tnone\n' > "$raw_dir/row.0"
  }
  cmd_probe_dns
  detect_pq_curve() { :; }
  resolve_probe_target() { echo "$1"; }
  probe_attempt() {
    case "$4" in
      1|2) echo "ok 50" ;;
      3) echo "fail peer_incompat" ;;
      4) echo "fail timeout" ;;
    esac
  }
  cmd_probe_all_inner curl "$STATE_DIR/mocktool" example.invalid
  cmd_probe_all_inner wget "$STATE_DIR/mocktool" wget.invalid
  probe_attempt() {
    case "$3" in
      EXAMPLE.INVALID/MixedCase) echo 'ok 31' ;;
      *) echo 'fail timeout' ;;
    esac
  }
  cmd_probe_all_inner curl "$STATE_DIR/mocktool" example.invalid/MixedCase
  probe_claim() { :; }
  probe_release() { :; }
  setup_probe_app_rule() { :; }
  cleanup_probe_app_rule() { :; }
  cmd_net_info() { :; }
  cmd_probe_all_inner() { return 1; }
  cmd_probe_tcp16() { :; }
  cmd_probe_dns() { :; }
  cmd_probe_tg() { :; }
  cmd_probe_dpi all
  echo "partial-exit=$?"
)
assert_contains "$probe_fixture" "partial-exit=1" "cleanup and later successes preserve the failed section"
assert_contains "$probe_fixture" "curve=native" "unsupported group falls back to native TLS defaults"
assert_contains "$probe_fixture" "network=timeout" "network failures never trigger a curve retry"
assert_contains "$probe_fixture" "caps=1,--http1.1,--http2,0,1" "full help and protocol features are checked separately"
assert_contains "$probe_fixture" "$(printf 'TG_AFFINITY\t-\t-\tunknown')" "unavailable DCs leave affinity unknown"
assert_contains "$probe_fixture" '"primary_media_dc": ""' "affinity JSON does not select a failed DC"
assert_not_contains "$probe_fixture" '"primary_media": true' "failed DCs are never indexed as primary"
assert_contains "$probe_fixture" "$(printf 'TG_MEDIA\tfail')" "a fast HTTP error page is not a media transfer"
assert_contains "$probe_fixture" "$(printf 'DNS_COUNTS\t0\t1\t1\t2\t0')" "keep DNS matches and timeouts separate"
assert_contains "$probe_fixture" "$(printf '\ttimeout\tTIMEOUT (2/3)')" "one match cannot hide two timeouts"
assert_contains "$probe_fixture" "$(printf '\ttls13_failed\tTLS 1.3: peer_incompat')" "TLS incompatibility preserves the reason"
assert_contains "$probe_fixture" "$(printf 'QUIC_STATUS\t0\texample.invalid\tfailed')" "QUIC failure alone does not identify a blocker"
assert_not_contains "$probe_fixture" "$(printf 'TLS_DIFF\t0\twget.invalid')" "wget cannot distinguish TLS versions"
assert_contains "$probe_fixture" "$(printf 'example.invalid/MixedCase\tsni_case_bypass')" "control keeps the original URL path"
assert_not_contains "$probe_fixture" "_blocked" "incompatible TLS is not classified as filtering"

section "DNS test: RFC 8484 Wire DoH, DoT probe, retries and answer substitution"

# The DNS test judges a resolver's answer against the encrypted resolvers' truth
# instead of a hand-written list of "suspicious" ranges, probes DoH via RFC 8484
# wire GET (?dns=...) with CA verification, and probes DoT even for resolvers
# that also speak DoH.
awk '/^doh_truth_ips\(\)/,/^cmd_probe_tg\(\)/' "$MODDIR/lib/ctl/probe.sh" | sed '/^cmd_probe_tg()/d' > "$SANDBOX/dns_helpers.sh"
awk '/^probe_tool\(\)/,/^}/' "$MODDIR/lib/probe.sh" >> "$SANDBOX/dns_helpers.sh"
awk '/^_probe_curl_caps\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/dns_helpers.sh"
cp "$MOCKBIN/curl" "$SANDBOX/curl.keep"

cat > "$SANDBOX/dns_kind.sh" <<'X'
#!/bin/sh
. "$1"
shift
dns_judge_ips "$(dns_udp_status "$1" "$2")" \
  "$(printf '%s\n' "$1" | nslookup_ips | tr '\n' ' ')" "$3"
X
k() { sh "$SANDBOX/dns_kind.sh" "$SANDBOX/dns_helpers.sh" "$1" "$2" "$3"; }

# 1. the kinds of a replaced answer, and the matched one
matched='Server:		8.8.8.8
Name:	rutracker.org
Address: 104.21.5.7'
stubbed='Server:		8.8.8.8
Name:	rutracker.org
Address: 198.18.0.5'
assert_eq "ok" "$(k "$matched" 0 "104.21.5.7 87.240.132.78")" "an answer that matches the truth is not a substitution"
assert_eq "stub" "$(k "$stubbed" 0 "104.21.5.7")" "an address the truth does not name is a substitution"
assert_eq "nxdomain" "$(k "** server can't find rutracker.org: NXDOMAIN" 0 "104.21.5.7")" "a denied name is a substitution"
assert_eq "nxdomain" "$(k 'server reports NXDOMAIN' 1 "104.21.5.7")" "explicit NXDOMAIN survives nslookup exit 1"
assert_eq "unknown" "$(k 'server reports NXDOMAIN' 1 '')" "negative answers without truth are unjudged"
assert_eq "unknown" "$(k 'Server: dns' 0 '')" "empty answers without truth are unjudged"
assert_eq "empty" "$(k 'Server:		8.8.8.8' 0 "104.21.5.7")" "NOERROR without an address is a substitution"
assert_eq "timeout" "$(k '' 1 "104.21.5.7")" "silence is a substitution"
assert_eq "unknown" "$(k "$stubbed" 0 '')" "with no truth nothing is judged"

# 1b. RFC 8484 wire DNS parser under both A, CNAME->A, NXDOMAIN and non-DNS input
printf '\000\000\201\200\000\001\000\001\000\000\000\000\011\162\165\164\162\141\143\153\145\162\003\157\162\147\000\000\001\000\001\300\014\000\001\000\001\000\000\001\054\000\004\150\025\005\007' > "$SANDBOX/wire_a.bin"
printf '\000\000\201\200\000\001\000\002\000\000\000\000\005\162\165\164\157\162\004\151\156\146\157\000\000\001\000\001\300\014\000\005\000\001\000\000\001\054\000\020\003\143\144\156\005\162\165\164\157\162\004\151\156\146\157\000\300\050\000\001\000\001\000\000\001\054\000\004\254\103\266\012' > "$SANDBOX/wire_cname.bin"
printf '\000\000\201\203\000\001\000\000\000\000\000\000\010\146\154\151\142\165\163\164\141\002\151\163\000\000\001\000\001' > "$SANDBOX/wire_nxd.bin"
printf '<html>505 HTTP Version Not Supported</html>' > "$SANDBOX/wire_html.bin"

wire_a_out=$(sh -c '. "$1"; _dns_wire_parse "$2"' _ "$SANDBOX/dns_helpers.sh" "$SANDBOX/wire_a.bin")
wire_cn_out=$(sh -c '. "$1"; _dns_wire_parse "$2"' _ "$SANDBOX/dns_helpers.sh" "$SANDBOX/wire_cname.bin")
wire_nxd_out=$(sh -c '. "$1"; _dns_wire_parse "$2"' _ "$SANDBOX/dns_helpers.sh" "$SANDBOX/wire_nxd.bin")
assert_contains "$wire_a_out" "104.21.5.7" "wire parser extracts direct A record IPv4"
assert_contains "$wire_cn_out" "172.67.182.10" "wire parser follows CNAME and extracts final A record"
assert_contains "$wire_nxd_out" "RCODE 3" "wire parser reports NXDOMAIN rcode cleanly"
sh -c '. "$1"; _dns_wire_parse "$2" >/dev/null 2>&1' _ "$SANDBOX/dns_helpers.sh" "$SANDBOX/wire_html.bin"
assert_rc 1 "$?" "wire parser rejects non-DNS HTML error pages"

# 2. cmd_probe_dns over mocks: RFC 8484 Wire DoH, DoH-only row, DoT next to DoH, UDP retry & substitution
mkdir -p "$SANDBOX/dns_lists" "$SANDBOX/dns_state"
cat > "$SANDBOX/dns_lists/probe_dns.list" <<'X'
MockA|10.9.9.9|https://mock-a/dns-query|mock-a.dot
MockB|10.9.9.10||
MockC|10.9.9.11|https://mock-c/dns-query|
MockDoH|-|https://mock-doh/dns-query|mock-doh.dot
X
cat > "$MOCKBIN/nslookup" <<'X'
#!/bin/sh
case "$1" in
  vk.ru)
    [ "$2" = "10.9.9.11" ] && exit 1
    printf 'Server:\t%s\n\nName:\tvk.ru\nAddress: 87.240.132.78\n' "${2:-8.8.8.8}"; exit 0 ;;
  gosuslugi.ru)
    printf 'Server:\t%s\n\nName:\tgosuslugi.ru\nAddress: 95.163.250.10\n' "${2:-8.8.8.8}"; exit 0 ;;
  rutracker.org)
    case "$2" in
      10.9.9.9) printf 'Server:\t10.9.9.9\n\nName:\trutracker.org\nAddress: 198.18.0.5\n'; exit 0 ;;
      10.9.9.10) printf "** server can't find rutracker.org: NXDOMAIN\n"; exit 0 ;;
      10.9.9.11)
        if [ ! -f "$MOCK_DIR/dns_retry_done" ]; then
          touch "$MOCK_DIR/dns_retry_done"
          exit 1
        fi
        printf 'Server:\t10.9.9.11\n\nName:\trutracker.org\nAddress: 104.21.5.7\n'; exit 0 ;;
    esac ;;
  rutor.info)
    case "$2" in
      10.9.9.9) printf 'Server:\t10.9.9.9\n\nName:\trutor.info\nAddress: 198.18.0.5\n'; exit 0 ;;
      10.9.9.10) printf 'Server:\t10.9.9.10\n\nName:\trutor.info\nAddress: 172.67.182.10\n'; exit 0 ;;
      10.9.9.11) printf 'Server:\t10.9.9.11\n\nName:\trutor.info\nAddress: 172.67.182.10\n'; exit 0 ;;
    esac ;;
  flibusta.is)
    printf 'Server:\t%s\n\nName:\tflibusta.is\nAddress: 104.21.5.7\n' "${2:-8.8.8.8}"; exit 0 ;;
esac
exit 1
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
if [ "$1" = "--help" ]; then
  if [ "${MOCK_NO_NEXT:-0}" = 1 ]; then echo "Usage: curl [options]"; exit 0; fi
  printf 'Usage: curl [options]\n  --next  next op\n  --http2  http2\n'
  exit 0
fi
case "$*" in *:853/*) touch "$MOCK_DIR/http_on_dot"; exit 56 ;; esac
[ -f "$MOCK_DIR/doh_mitm" ] && exit 60
[ -f "$MOCK_DIR/doh_noca" ] && { printf 'curl: (35) SSL: unable to get local issuer certificate\n' >&2; exit 35; }
[ -f "$MOCK_DIR/doh_blocked" ] && exit 28

write_wire() {
  local target="$1" url="$2"
  local rc=0
  case "$url" in
    *dns.google/resolve*rutracker.org*)
      [ -n "$target" ] && printf '{"Status":0,"Answer":[{"data":"104.21.5.7"}]}' > "$target" || printf '{"Status":0,"Answer":[{"data":"104.21.5.7"}]}' ;;
    *mock-a/dns-query*)
      [ -n "$target" ] && printf '\000\000\201\200\000\001\000\001\000\000\000\000\011\162\165\164\162\141\143\153\145\162\003\157\162\147\000\000\001\000\001\300\014\000\001\000\001\000\000\001\054\000\004\127\360\204\116' > "$target" ;;
    *mock-c/dns-query*BXJ1dG9y*|*mock-doh/dns-query*BXJ1dG9y*)
      [ -n "$target" ] && printf '\000\000\201\200\000\001\000\002\000\000\000\000\005\162\165\164\157\162\004\151\156\146\157\000\000\001\000\001\300\014\000\005\000\001\000\000\001\054\000\020\003\143\144\156\005\162\165\164\157\162\004\151\156\146\157\000\300\050\000\001\000\001\000\000\001\054\000\004\254\103\266\012' > "$target" ;;
    *mock-c/dns-query*|*mock-doh/dns-query*)
      [ -n "$target" ] && printf '\000\000\201\200\000\001\000\001\000\000\000\000\011\162\165\164\162\141\143\153\145\162\003\157\162\147\000\000\001\000\001\300\014\000\001\000\001\000\000\001\054\000\004\150\025\005\007' > "$target" ;;
    *) rc=7 ;;
  esac
  return $rc
}

outf=""; last_rc=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) outf="$2"; shift 2 ;;
    --next) outf=""; shift ;;
    https://*) write_wire "$outf" "$1"; last_rc=$?; outf=""; shift ;;
    -m|-H|--connect-timeout|--capath|--resolve|-w) shift 2 ;;
    *) shift ;;
  esac
done
exit $last_rc
X
printf 'placeholder' > "$MODDIR/bin/pkglist.jar"
cat > "$MOCKBIN/app_process" <<'X'
#!/bin/sh
[ "$2" = com.deathwatcher.DotProbe ] || exit 1
[ -s "$CLASSPATH" ] || exit 1
echo run >> "$MOCK_DIR/dot_runs"
cat > "$MOCK_DIR/dot_input"
# The hostname-only resolver finished first.
printf '3\tpartial\trutracker.org=192.0.2.1\trutor.info=nxdomain\tflibusta.is=timeout\n'
case "${MOCK_DOT:-answered}" in
  missing) exit 1 ;;
  answered) printf '0\tanswered\trutracker.org=192.0.2.2\trutor.info=192.0.2.3\tflibusta.is=192.0.2.4\n' ;;
  *) printf '0\t%s\trutracker.org=%s\trutor.info=%s\tflibusta.is=%s\n' "$MOCK_DOT" "$MOCK_DOT" "$MOCK_DOT" "$MOCK_DOT" ;;
esac
X
chmod 0755 "$MOCKBIN/nslookup" "$MOCKBIN/curl" "$MOCKBIN/app_process"

dns_run() { LISTS_DIR="$SANDBOX/dns_lists" STATE_DIR="$SANDBOX/dns_state" sh -c '. "$1"; cmd_probe_dns' _ "$SANDBOX/dns_helpers.sh" 2>/dev/null; }

rm -f "$MOCK_DIR/dot_runs" "$MOCK_DIR/http_on_dot" "$MOCK_DIR/doh_blocked" "$MOCK_DIR/doh_mitm" "$MOCK_DIR/doh_noca" "$MOCK_DIR/dns_retry_done"
dns_out=$(dns_run)
assert_eq "4" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$1 == "DNS"' | wc -l | tr -d ' ')" "one DNS line per resolver including DoH-only row"
assert_eq "9" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$1 == "DNS" { print NF }' | sort -u | tr -d ' ')" "a DNS line carries nine fields"
assert_eq "measured" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$1 == "DNS_TRUTH" { print $2 }')" "the truth is measured by the run's own RFC 8484 DoH probes"
assert_eq "3" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$1 == "DNS_TRUTH" { print $3 }')" "the measured truth carries the resolvers' wire A answers"
assert_eq "ok" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $6 }')" "RFC 8484 wire DoH probe succeeds on MockA"
assert_eq "run" "$(cat "$MOCK_DIR/dot_runs")" "one app_process per resolver sweep"
assert_eq "$(printf '0\t10.9.9.9\tmock-a.dot\n3\t-\tmock-doh.dot')" "$(cat "$MOCK_DIR/dot_input")" "DoT uses configured IP and TLS name or resolves the name alone"
assert_no_file "$MOCK_DIR/http_on_dot" "no HTTP request is sent to port 853"
assert_eq "answered" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $7 }')" "valid A answers on authenticated DoT"
assert_eq "partial" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockDoH" { print $7 }')" "out-of-order DoT output stays attached to its own resolver"
assert_contains "$dns_out" "$(printf 'DNS_DOT\t3\trutracker.org=192.0.2.1\trutor.info=nxdomain\tflibusta.is=timeout')" "individual DoT results survive export"
assert_eq "none" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockB" { print $7 }')" "a resolver without DoT is not probed on 853"
assert_eq "none" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockDoH" { print $5 }')" "DoH-only row with ip=- keeps udp_live=none"
assert_eq "ok" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockDoH" { print $6 }')" "DoH-only row probes RFC 8484 DoH cleanly"
assert_eq "ok" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockC" { print $5 }')" "gosuslugi.ru fallback recovers udp_live when vk.ru drops"
assert_eq "stub" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $8 }')" "a stub answer is reported as substitution"
assert_eq "nxdomain" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockB" { print $8 }')" "a denied name on any blocked domain is reported as substitution"
assert_eq "ok" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockC" { print $8 }')" "UDP retry + truth match keeps MockC clean"
assert_contains "$dns_out" "Fake-IP (198.18.0.5)" "the fake-ip stub is named in the detail"

dns_native=$(LISTS_DIR="$SANDBOX/dns_lists" STATE_DIR="$SANDBOX/dns_state" sh -c '
  . "$1"
  probe_tool() { echo none; return 1; }
  cmd_probe_dns
' _ "$SANDBOX/dns_helpers.sh")
assert_eq "answered" "$(printf '%s\n' "$dns_native" | awk -F'\t' '$3 == "MockA" { print $7 }')" "DoT still runs without curl or wget"
assert_eq "none" "$(printf '%s\n' "$dns_native" | awk -F'\t' '$3 == "MockA" { print $6 }')" "DoH remains unavailable without curl"
for result in no_reply timeout cert no_ca; do
  dns_out=$(MOCK_DOT="$result" dns_run)
  assert_eq "$result" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $7 }')" "DoT distinguishes $result"
done
dns_out=$(MOCK_DOT=missing dns_run)
assert_eq "skip" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $7 }')" "a lost worker response cannot prove a network failure"
rm -f "$MOCKBIN/app_process" "$MODDIR/bin/pkglist.jar"
dns_out=$(dns_run)
assert_eq "skip" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $7 }')" "missing Java helper leaves DoT unmeasured"
assert_not_contains "$dns_out" "DNS_DOT" "a new sweep cannot reuse stale DoT results"

touch "$MOCK_DIR/doh_mitm"
dns_out=$(dns_run)
assert_eq "cert" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $6 }')" "rc 60 on DoH only proves a certificate error"
rm -f "$MOCK_DIR/doh_mitm"
touch "$MOCK_DIR/doh_noca"
dns_out=$(dns_run)
assert_eq "no_ca" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $6 }')" "an unverifiable DoH chain is reported as missing CA"
rm -f "$MOCK_DIR/doh_noca"

# A build without --next still has to send all three DNS queries.
dns_single=$(MOCK_NO_NEXT=1 dns_run)
assert_eq "ok" "$(printf '%s\n' "$dns_single" | awk -F'\t' '$3 == "MockDoH" { print $6 }')" "ungrouped DoH covers all three domains"
assert_eq "measured" "$(printf '%s\n' "$dns_single" | awk -F'\t' '$1 == "DNS_TRUTH" { print $2 }')" "ungrouped queries preserve reference coverage"

# Every encrypted resolver dark: the truth cannot be measured, and a plain stub
# answer must stay unjudged instead of passing as clean. A fake-IP is still a
# substitution — that range needs no reference to be recognised.
touch "$MOCK_DIR/doh_blocked"
dns_out=$(dns_run)
assert_eq "none" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$1 == "DNS_TRUTH" { print $2 }')" "with every DoH dark the truth is reported as not measured"
assert_eq "unknown" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockC" { print $8 }')" "an address that cannot be judged stays unknown"
assert_eq "stub" "$(printf '%s\n' "$dns_out" | awk -F'\t' '$3 == "MockA" { print $8 }')" "a fake-IP answer is a substitution even with no truth"

rm -f "$MOCK_DIR/dot_runs" "$MOCK_DIR/dot_input" "$MOCK_DIR/doh_blocked" "$MOCK_DIR/dns_retry_done" "$MOCKBIN/nslookup"
cp "$SANDBOX/curl.keep" "$MOCKBIN/curl"

section "TCP16 volume probe: the step that died is the mark"

# The transfer-window filter cuts a session after a volume, so the probe has to
# accumulate on one keep-alive connection (curl shares its connection cache
# across --next segments) instead of firing one oversized request. What the row
# reports is the kilobyte where the session died, not a coarse bucket.
mkdir -p "$SANDBOX/t16_lists"
printf 'Hetzner_HE-01|10.1.2.3|443|\n' > "$SANDBOX/t16_lists/tcp16.list"
awk '/^cmd_probe_tcp16\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" > "$SANDBOX/t16_helpers.sh"
awk '/^probe_tool\(\)/,/^}/' "$MODDIR/lib/probe.sh" >> "$SANDBOX/t16_helpers.sh"
awk '/^_probe_curl_caps\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/t16_helpers.sh"
cat >> "$SANDBOX/t16_helpers.sh" <<'X'
record_tcp16_detection() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$SANDBOX/t16_rec.txt"; }
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  '--help all') printf 'Usage: curl [options]\n  --next  Use a separate operation\n  --http1.1  Use HTTP 1.1\n'; exit 0 ;;
  *--next*)
    # Assert --http1.1, HEAD (-I), and constant 4096-byte X-Pad headers across all 10 steps
    case "$*" in *--http1.1*) : ;; *) echo "MISSING_HTTP11" >&2; exit 90 ;; esac
    case "$*" in *" -I "*|"-I "*) : ;; *) echo "MISSING_HEAD" >&2; exit 91 ;; esac
    max_pad=$(printf '%s\n' "$@" | awk '/^X-Pad: /{ l = length($0) - 7; if (l > m) m = l } END { print m + 0 }')
    if [ "$max_pad" -ne 4096 ]; then echo "BAD_PAD_LEN=$max_pad" >&2; exit 92; fi
    n=$(cat "$MOCK_DIR/t16_segments" 2>/dev/null)
    [ -n "$n" ] || n=10
    i=0
    while [ "$i" -lt "$n" ]; do
      case "${MOCK_TCP_SEQUENCE:-}:$i" in
        zeros:4) printf '000 0\n000 0\n000 0\n000 0\n000 0\n000 0\n'; exit 56 ;;
        reconnect:4|*:0) printf '200 1\n' ;;
        *) printf '200 0\n' ;;
      esac
      i=$((i + 1))
    done
    [ "${MOCK_TCP_SEQUENCE:-}" = badexit ] && exit 56
    [ "$n" -lt 10 ] && exit 56
    exit 0 ;;
esac
[ -f "$MOCK_DIR/t16_dead" ] && exit 7
printf '0.042'
exit 0
X
chmod 0755 "$MOCKBIN/curl"
t16_run() { LISTS_DIR="$SANDBOX/t16_lists" STATE_DIR="$SANDBOX" SANDBOX="$SANDBOX" sh -c '. "$1"; cmd_probe_tcp16' _ "$SANDBOX/t16_helpers.sh" 2>/dev/null; }

rm -f "$SANDBOX/t16_rec.txt" "$MOCK_DIR/t16_dead"
echo 2 > "$MOCK_DIR/t16_segments"
t16_out=$(t16_run)
assert_contains "$t16_out" "$(printf 'T16\t0\tHetzner_HE-01\t10.1.2.3\t443\tdetected\t12KB')" "a session cut on the third step is reported at 12 KB"
assert_contains "$(cat "$SANDBOX/t16_rec.txt" 2>/dev/null)" "Hetzner_HE-01|10.1.2.3|12KB" "a detected window is recorded for the ASN map"

echo 5 > "$MOCK_DIR/t16_segments"
t16_out=$(t16_run)
assert_contains "$t16_out" "$(printf 'T16\t0\tHetzner_HE-01\t10.1.2.3\t443\tdetected\t24KB')" "a session cut at 24 KB inside the 40 KB window is detected"

echo 1 > "$MOCK_DIR/t16_segments"
t16_out=$(t16_run)
assert_contains "$t16_out" "$(printf '\tearly\t8KB')" "a session cut before the window is not called a volume filter"

echo 10 > "$MOCK_DIR/t16_segments"
t16_out=$(t16_run)
assert_contains "$t16_out" "$(printf '\tclean\t42ms')" "all 10 steps answered (40 KB) means clean"

for seq in zeros reconnect badexit; do
  t16_out=$(MOCK_TCP_SEQUENCE="$seq" t16_run)
  assert_contains "$t16_out" "$(printf '\tinconclusive\t')" "TCP16 refuses a clean result for $seq"
done
touch "$MOCK_DIR/t16_dead"
t16_out=$(t16_run)
assert_contains "$t16_out" "$(printf '\tunreachable\t0KB')" "a host that refuses the baseline is unreachable"

rm -f "$MOCK_DIR/t16_dead" "$MOCK_DIR/t16_segments"
cp "$SANDBOX/curl.keep" "$MOCKBIN/curl"

section "White-SNI search: which name survives the filter on a blocked operator"

# Test 4 answers the question the other checks leave open: "the operator is
# blocked — so what do I put in the fake instead of a name it cuts?". Both a
# killed handshake (SNI filter) and a transfer-window cut (TCP16 volume) trigger
# white-SNI search on the lowest-RTT blocked IP; if candidates still die only on
# the padded payload (no TLS rejection), the operator is reported as pure volume.
mkdir -p "$SANDBOX/wl_lists" "$SANDBOX/wl_state"
printf 'Hetzner_HE-01|10.1.2.3|443|\nHetzner_HE-02|10.1.2.4|443|\nCloudflare_CF-01|10.9.9.9|443|\nCloudflare_HTTP_CF-09|10.9.9.8|80|\n' > "$SANDBOX/wl_lists/tcp16.list"
printf 'ya.ru\nvk.com\nok.ru\n' > "$SANDBOX/wl_lists/whitelist_sni.list"
: > "$SANDBOX/wl_helpers.sh"
for wl_fn in wl_as_key _wl_base _wl_try _wl_batch cmd_probe_whitelist; do
  awk -v f="$wl_fn" 'index($0, f "()") == 1 { p = 1 } p { print } p && /^}$/ { p = 0 }' \
    "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/wl_helpers.sh"
done
awk '/^probe_tool\(\)/,/^}/' "$MODDIR/lib/probe.sh" >> "$SANDBOX/wl_helpers.sh"
awk '/^_probe_curl_caps\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/wl_helpers.sh"

cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  *--help*) echo "--http1.1"; exit 0 ;;
esac
case " $* " in
  *" -I "*) : ;;
  *) exit 2 ;;
esac
case "$*" in
  *--http1.1*) : ;;
  *) exit 2 ;;
esac
case "$*" in
  *'10.1.2.4'*) rtt=0.005 ;;
  *) rtt=0.025 ;;
esac
case "$*" in
  *'%{http_code}'*) out=200 ;;
  *) out="$rtt" ;;
esac
case "$*" in
  *"--resolve example.com:443:"*)
    for ip in $(cat "$MOCK_DIR/wl_tls" 2>/dev/null); do
      case "$*" in *"$ip"*) exit 35 ;; esac
    done
    for ip in $(cat "$MOCK_DIR/wl_cut" 2>/dev/null); do
      case "$*" in
        *"$ip"*) case "$*" in *X-Pad*) exit 56 ;; esac ;;
      esac
    done
    printf '%s' "$out"
    exit 0 ;;
  *--resolve*)
    [ -f "$MOCK_DIR/wl_ban" ] && exit 7
    for n in $(cat "$MOCK_DIR/wl_allow" 2>/dev/null); do
      case "$*" in *"--resolve $n:443:"*) printf '%s' "$out"; exit 0 ;; esac
    done
    for ip in $(cat "$MOCK_DIR/wl_cut" 2>/dev/null); do
      case "$*" in
        *"$ip"*)
          case "$*" in *X-Pad*) exit 56 ;; esac
          printf '%s' "$out"; exit 0 ;;
      esac
    done
    exit 35 ;;
esac
printf '%s' "$out"
exit 0
X
chmod 0755 "$MOCKBIN/curl"
wl_run() {
  LISTS_DIR="$SANDBOX/wl_lists" STATE_DIR="$SANDBOX/wl_state" SANDBOX="$SANDBOX" \
    sh -c '. "$1"; cmd_probe_whitelist' _ "$SANDBOX/wl_helpers.sh" 2>/dev/null
}

rm -f "$MOCK_DIR/wl_ban"
: > "$MOCK_DIR/wl_allow"
: > "$MOCK_DIR/wl_tls"
printf '10.1.2.3\n10.1.2.4\n' > "$MOCK_DIR/wl_cut"

wl_out=$(wl_run)
assert_contains "$wl_out" "$(printf 'WL\t0\tHetzner\tHetzner_HE-02\t10.1.2.4\tvolume\t2')" "volume cut picks lowest-RTT blocked IP and falls back to volume when candidates die on padding"
assert_contains "$wl_out" "$(printf 'WL\t1\tCloudflare\t-\t-\tclean\t1')" "an operator with nothing blocked is clean, and port 80 is out of scope"
assert_contains "$wl_out" "$(printf 'WL_SUM\t2\t1\t0')" "the sum carries the denominator: 2 operators, 1 blocked, 0 found"

printf 'vk.com\n' > "$MOCK_DIR/wl_allow"
wl_out=$(wl_run)
assert_contains "$wl_out" "$(printf 'WL\t0\tHetzner\tHetzner_HE-02\t10.1.2.4\tfound\tvk.com')" "white-SNI search also runs on TCP16 volume blocks and finds bypassing names"

: > "$MOCK_DIR/wl_cut"
printf '10.1.2.3\n10.1.2.4\n' > "$MOCK_DIR/wl_tls"
wl_out=$(wl_run)
assert_contains "$wl_out" "$(printf 'WL\t0\tHetzner\tHetzner_HE-01\t10.1.2.3\tfound\tvk.com')" "a killed handshake is searched and the surviving name is reported"

: > "$MOCK_DIR/wl_allow"
wl_out=$(wl_run)
assert_contains "$wl_out" "$(printf '\tnone\t3')" "an exhausted pool with no success is 'none', with the count of names tried"

touch "$MOCK_DIR/wl_ban"
wl_out=$(wl_run)
assert_contains "$wl_out" "$(printf '\tbanned\t3')" "every attempt dying before the handshake stops the search as a ban"
assert_not_contains "$wl_out" "$(printf '\tfound\t')" "a banned operator reports no name"

rm -f "$MOCK_DIR/wl_ban" "$MOCK_DIR/wl_cut" "$MOCK_DIR/wl_tls" "$MOCK_DIR/wl_allow"
cp "$SANDBOX/curl.keep" "$MOCKBIN/curl"

section "Telegram affinity: primary_media matches the lowest-latency media DC"

mkdir -p "$SANDBOX/tg_lists" "$SANDBOX/tg_state"
printf 'DC2|149.154.167.51|443\nDC4|149.154.167.91|443\n' > "$SANDBOX/tg_lists/probe_tg.list"
awk '/^cmd_probe_tg\(\)/,/^}$/' "$MODDIR/lib/ctl/probe.sh" > "$SANDBOX/tg_helpers.sh"
awk '/^probe_tool\(\)/,/^}/' "$MODDIR/lib/probe.sh" >> "$SANDBOX/tg_helpers.sh"
awk '/^json_str\(\)/,/^}/' "$MODDIR/lib/ctl/core.sh" >> "$SANDBOX/tg_helpers.sh"
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  *149.154.167.51*) printf '0.015'; exit 35 ;;
  *149.154.167.91*) printf '0.090' ;;
  *telegram.org*) printf '206 262144 2621440' ;;
esac
exit 0
X
chmod 0755 "$MOCKBIN/curl"
tg_out=$(LISTS_DIR="$SANDBOX/tg_lists" STATE_DIR="$SANDBOX/tg_state" TG_AFFINITY_FILE="$SANDBOX/tg_state/tg_affinity.json" \
  sh -c '. "$1"; cmd_probe_tg' _ "$SANDBOX/tg_helpers.sh" 2>/dev/null)
assert_contains "$tg_out" "$(printf 'TG_MEDIA\tok\t2.5 MB/s')" "media response has status, positive size and speed"
assert_contains "$tg_out" "$(printf 'TG_AFFINITY\tDC2\t149.154.167.51\tprimary_media\t15ms')" "DC2 wins primary_media on lower latency"
tg_json=$(cat "$SANDBOX/tg_state/tg_affinity.json" 2>/dev/null)
assert_contains "$tg_json" '"DC2": {"ip": "149.154.167.51", "port": 443, "status": "ok", "latency_ms": 15, "primary_media": true}' "DC2 has primary_media true in affinity JSON"
assert_contains "$tg_json" '"DC4": {"ip": "149.154.167.91", "port": 443, "status": "ok", "latency_ms": 90, "primary_media": false}' "slower DC4 has primary_media false in affinity JSON"
cp "$SANDBOX/curl.keep" "$MOCKBIN/curl"

section "Phase 1-3 ctl hardening (lint, @up:, uid0 refcount, stab curl rc, cache, smart_bench)"

# 1. lint rejects command substitution and unsafe path without executing as root
pwn="$SANDBOX/lint_pwned"
printf 'FOO=$(touch "%s")\n' "$pwn" > "$SANDBOX/bad_cmd.conf"
ctl lint "$SANDBOX/bad_cmd.conf"
assert_rc 1 "$ctl_rc" "lint rejects shell command substitution"
assert_no_file "$pwn" "lint never executed untrusted config"

printf 'NFQWS_ARGS_CUSTOM="--lua-init @/sdcard/evil.lua"\n' > "$SANDBOX/bad_path.conf"
ctl lint "$SANDBOX/bad_path.conf"
assert_rc 1 "$ctl_rc" "lint rejects space-separated untrusted @path"

# 2. strategy-save-b64 checks candidate independent of active NFQWS_EXTRA_ARGS
printf 'NFQWS_EXTRA_ARGS="--qnum=300"\n' >> "$CONFFILE"
ctl strategy-save-b64 "evil_strat" "$(b64 'NFQWS_ARGS_CUSTOM="--lua-init @/sdcard/evil.lua"')"
assert_rc 1 "$ctl_rc" "strategy-save-b64 rejects untrusted candidate regardless of NFQWS_EXTRA_ARGS"
assert_no_file "$USER_STRATEGIES_DIR/evil_strat.conf" "unsafe user strategy is not saved"
conf_reset

# 3. Missing @up: file must fail save-list-b64 without wiping existing user.list
printf 'keepme.example\n' > "$LISTS_DIR/user.list"
ctl save-list-b64 user "@up:$STATE_DIR/no_such_upload"
assert_rc 1 "$ctl_rc" "save-list-b64 rejects missing @up: payload"
assert_contains "$(cat "$LISTS_DIR/user.list")" "keepme.example" "failed save-list-b64 preserves existing user.list"

# 4. apps.list / home_wifi.list aliases & get-list-chunk page clamp
ctl save-list-b64 home_wifi.list "$(b64 'TestHomeSSID')"
assert_rc 0 "$ctl_rc" "save-list-b64 accepts home_wifi.list alias"
assert_contains "$(cat "$CONFDIR/home_wifi.list")" "TestHomeSSID" "home_wifi.list updated cleanly"
ctl get-list-chunk user 0 10
assert_rc 0 "$ctl_rc" "get-list-chunk clamps page < 1 to 1"
assert_contains "$ctl_out" "keepme.example" "clamped page 1 returns first chunk"

# 5. add-domain invalidates LIST_COUNTS_CACHE & set-strategy updates STAT_NAME
ctl add-domain cached-check.example
assert_rc 0 "$ctl_rc" "add-domain exits 0"
ctl json-status
assert_contains "$(cat "$LISTS_DIR/user.list")" "cached-check.example" "add-domain appended domain"
ctl set-strategy alt >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "set-strategy alt exits 0"
assert_eq "alt" "$(cat "$ACTIVE_FILE" 2>/dev/null)" "ACTIVE_FILE reflects alt"
if [ -f "$ARGS_FILE" ]; then
  assert_contains "$(cat "$ARGS_FILE")" ":name=alt" "ARGS_FILE smartstat name reflects new strategy alt"
fi
ctl set-strategy default >/dev/null 2>&1

# 6. import-add-b64 log redaction (no raw base64 payload logged)
: > "$SERVICE_LOG"
imp_name_b64=$(b64 'safeimp')
imp_b64=$(b64 'NFQWS_ARGS="--filter-tcp=443"
TCP_PORTS=443')
ctl import-add-b64 "$imp_name_b64" "$imp_b64"
assert_rc 0 "$ctl_rc" "import-add-b64 succeeds"
assert_not_contains "$(cat "$SERVICE_LOG")" "$imp_b64" "user action log omits raw base64 on import-add-b64"
ctl delete-import "safeimp" >/dev/null 2>&1

# 7. uid0_probe_rule refcount preserves existing uid 0 rule & nests cleanly
conf_reset
printf 'WATCHDOG=0\nIPV6_ENABLED=0\n' >> "$CONFFILE"
ctl set APP_MODE include >/dev/null 2>&1
printf 'root\n' > "$CONFDIR/apps.list"
printf 'package:root uid:0\npackage:com.termux uid:10201\n' > "$SANDBOX/pm_uid0.txt"
_old_pm_f="${MOCK_PM_FILE:-}"
MOCK_PM_FILE="$SANDBOX/pm_uid0.txt"; export MOCK_PM_FILE
svc start >/dev/null 2>&1
reload_conf
setup_probe_app_rule
assert_contains "$(ipt_rules "$IPT_GROUP_APP")" "--uid-owner 0" "setup_probe_app_rule keeps uid 0 when root is in apps.list"
cleanup_probe_app_rule
assert_contains "$(ipt_rules "$IPT_GROUP_APP")" "--uid-owner 0" "cleanup_probe_app_rule preserves pre-existing root uid 0 rule"

printf 'com.termux\n' > "$CONFDIR/apps.list"
rm -f "$STATE_DIR/probe_uid0.count" "$STATE_DIR/probe_uid0.added" "$STATE_DIR/probe_uid0.pids"
svc restart >/dev/null 2>&1
reload_conf
setup_probe_app_rule
uid0_probe_rule_acquire
assert_contains "$(ipt_rules "$IPT_GROUP_APP")" "--uid-owner 0" "nested uid0 acquire keeps uid 0 rule"
cleanup_probe_app_rule
assert_contains "$(ipt_rules "$IPT_GROUP_APP")" "--uid-owner 0" "first release leaves uid 0 rule for remaining holder"
uid0_probe_rule_release
assert_not_contains "$(ipt_rules "$IPT_GROUP_APP")" "--uid-owner 0" "final release removes temporary uid 0 rule"
MOCK_PM_FILE="$_old_pm_f"; export MOCK_PM_FILE
rm -f "$SANDBOX/pm_uid0.txt"
conf_reset
svc stop >/dev/null 2>&1

# 8. probe-cancel cleans smart_bench state files
touch "$STATE_DIR/smart_bench" "$STATE_DIR/smart_bench.0" "$STATE_DIR/smart_bench.seen"
ctl probe-cancel >/dev/null 2>&1
assert_no_file "$STATE_DIR/smart_bench" "probe-cancel cleans smart_bench"
assert_no_file "$STATE_DIR/smart_bench.0" "probe-cancel cleans smart_bench.0"
assert_no_file "$STATE_DIR/smart_bench.seen" "probe-cancel cleans smart_bench.seen"

# 9. probe-stability fails tick on non-zero curl exit even when HTTP code is 200
cat > "$MOCKBIN/curl" <<'X'
printf '200\t10\t25'
exit 18
X
chmod 0755 "$MOCKBIN/curl"
PROBE_STAB_SLEEP=0 ctl probe-stability stab.example 10
assert_contains "$ctl_out" "$(printf '\tfail\t')" "probe-stability marks curl exit 18 as fail despite HTTP 200"
assert_not_contains "$ctl_out" "$(printf '\tok\t')" "probe-stability does not mark partial transfer rc=18 as ok"
cp "$TESTS_DIR/lib/mock/curl" "$MOCKBIN/curl"

# 10. doctor checks xt_owner 3.18 bug & conflicting third-party NFQUEUE rules
MOCK_OWNER_BROKEN=0 ctl doctor
assert_contains "$ctl_out" "$(printf 'ok\tnfq_rival\t')" "doctor reports no conflicting NFQUEUE rules on clean table"
assert_contains "$ctl_out" "$(printf 'ok\towner\t')" "doctor reports xt_owner available when healthy"

MOCK_OWNER_BROKEN=1 ctl doctor
assert_contains "$ctl_out" "$(printf 'fail\towner\t')" "doctor flags broken xt_owner in mangle POSTROUTING"

_riv_dir="$SANDBOX/rivals"
mkdir -p "$_riv_dir/nfqttl"
printf 'id=nfqttl\nname=NFQ TTL Module\n' > "$_riv_dir/nfqttl/module.prop"
printf 'iptables -t mangle -A nfqttl_out -j NFQUEUE --queue-num 1\n' > "$_riv_dir/nfqttl/service.sh"
iptables -w -t mangle -N nfqttl_out
iptables -w -t mangle -A nfqttl_out -j NFQUEUE --queue-num 1 --queue-bypass
NFQWS_MODULES_DIR="$_riv_dir" ctl doctor
assert_contains "$ctl_out" "$(printf 'warn\tnfq_rival\t')" "doctor warns about conflicting third-party NFQUEUE rule"
assert_contains "$ctl_out" "NFQ TTL Module" "doctor attributes conflicting NFQUEUE rule to rival Magisk/KSU module"
iptables -w -t mangle -F nfqttl_out
iptables -w -t mangle -X nfqttl_out

iptables -w -t mangle -A POSTROUTING -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass
NFQWS_MODULES_DIR="$_riv_dir" ctl doctor
assert_contains "$ctl_out" "$(printf 'fail\tnfq_rival\t')" "doctor marks third-party collision on NFQUEUE_NUM as fail"
while iptables -w -t mangle -D POSTROUTING -j NFQUEUE --queue-num "$NFQUEUE_NUM" --queue-bypass 2>/dev/null; do :; done
rm -rf "$_riv_dir"

section "13-repo audit: doctor tcp_ts, http_451, domain-check Fake-IP, YT Range-GET"
# 1. doctor reports net.ipv4.tcp_timestamps state
_ts_sys="$SANDBOX/tssys"
mkdir -p "$_ts_sys/net/ipv4"
printf '1\n' > "$_ts_sys/net/ipv4/tcp_timestamps"
PROC_SYS_ROOT="$_ts_sys" ctl doctor
assert_contains "$ctl_out" "$(printf 'ok\ttcp_ts\t')" "doctor emits ok tcp_ts when net.ipv4.tcp_timestamps=1"
printf '0\n' > "$_ts_sys/net/ipv4/tcp_timestamps"
PROC_SYS_ROOT="$_ts_sys" ctl doctor
assert_contains "$ctl_out" "$(printf 'warn\ttcp_ts\t')" "doctor emits warn tcp_ts when net.ipv4.tcp_timestamps=0"
rm -rf "$_ts_sys"

# 2. probe_attempt classifies HTTP 451 distinctly from rc=22/429
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
if [ "${MOCK_HTTP_STATUS:-200}" = "429" ]; then
  printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://example.com/\nHTTP_CODE:429\n'
  exit 22
fi
printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://example.com/\nHTTP_CODE:%s\n' "${MOCK_HTTP_STATUS:-451}"
exit 0
X
chmod 0755 "$MOCKBIN/curl"
MOCK_HTTP_STATUS=451
export MOCK_HTTP_STATUS
_r451=$(. "$MODDIR/lib/ctl/core.sh"; . "$MODDIR/lib/ctl/probe.sh"; probe_attempt curl "$MOCKBIN/curl" example.com 3)
assert_eq "fail http_451" "$_r451" "probe_attempt marks HTTP 451 as fail http_451"
MOCK_HTTP_STATUS=429
_r429=$(. "$MODDIR/lib/ctl/core.sh"; . "$MODDIR/lib/ctl/probe.sh"; probe_attempt curl "$MOCKBIN/curl" example.com 3)
assert_match "$_r429" "^ok " "probe_attempt still treats HTTP 429 (curl rc 22) as reachable ok"
unset MOCK_HTTP_STATUS

# 3. domain-check flags Fake-IP 198.18.0.0/15 and resolves DoH real IP
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
echo "PING blocked.example (198.18.0.5) 56(84) bytes of data."
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
case "$*" in
  *dns-query*) printf '{"Answer":[{"type":1,"data":"93.184.216.34"}]}\n'; exit 0 ;;
esac
printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://blocked.example/\nHTTP_CODE:200\n'
exit 0
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
ctl domain-check blocked.example
assert_contains "$ctl_out" "$(printf 'FAKE_IP\t198.18.0.5')" "domain-check emits FAKE_IP on 198.18.0.0/15 DNS response"
assert_contains "$ctl_out" "$(printf 'REAL_IP\t93.184.216.34')" "domain-check resolves true DoH IP alongside Fake-IP"

# 4. googlevideo-discovery video Range-GET probe (ok vs degraded vs fail)
printf 'rr1---sn-test.googlevideo.com\n' > "$GOOGLEVIDEO_CACHE_FILE"
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
echo "PING rr1 (142.250.74.14) 56(84) bytes of data."
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
case "$*" in
  *watch*)
    if [ "${MOCK_GV_MODE:-ok}" = "ok" ]; then
      # Write watch HTML containing an escaped videoplayback URL to -o file
      outf=""
      prev=""
      for a in "$@"; do
        if [ "$prev" = "-o" ]; then outf="$a"; break; fi
        prev="$a"
      done
      if [ -n "$outf" ]; then
        printf '{"url":"https:\\/\\/rr1---sn-test.googlevideo.com\\/videoplayback?id=1\\u0026itag=18"}\n' > "$outf"
      fi
    fi
    exit 0
    ;;
  *videoplayback*)
    printf '206\t1024\n'; exit 0 ;;
  *report_error*)
    if [ "${MOCK_GV_MODE:-ok}" = "fail" ]; then printf '000'; exit 28; fi
    printf '404'; exit 0 ;;
esac
exit 0
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
export NFQWS_GV_MEDIA_TEST=1
MOCK_GV_MODE=ok ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_VIDEO\tok')" "googlevideo-discovery emits GOOGLEVIDEO_VIDEO ok on 206 Range-GET"
MOCK_GV_MODE=degraded ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_VIDEO\tdegraded')" "googlevideo-discovery emits degraded when report_error answers without video chunk"
MOCK_GV_MODE=fail ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_VIDEO\tfail')" "googlevideo-discovery emits fail when both media and transport fail"
unset NFQWS_GV_MEDIA_TEST MOCK_GV_MODE
rm -f "$GOOGLEVIDEO_CACHE_FILE"

# 5. SABR-only YouTube + HTTP/3 GGC + TLS-CH blackhole + rr1..rr4 pool scan
section "4-target audit: SABR/H3 GGC probe, adaptive TCP16 download, body markers & !domain"
printf 'rr1---sn-sabrtest.googlevideo.com\n' > "$GOOGLEVIDEO_CACHE_FILE"
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
echo "PING rr1 (142.250.74.14) 56(84) bytes of data."
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  --version) echo "Features: HTTP2 HTTP3 SSL"; exit 0 ;;
  "--help all") echo "  --http3-only  HTTP/3"; exit 0 ;;
  --help) echo "Short help"; exit 0 ;;
esac
case "$*" in
  *dns.google/resolve*)
    echo '{"Answer":[{"type":1,"data":"142.250.74.14"}]}'
    exit 0 ;;
  *watch*)
    outf=""; prev=""
    for a in "$@"; do if [ "$prev" = "-o" ]; then outf="$a"; break; fi; prev="$a"; done
    [ -n "$outf" ] && printf '{"streamingData":{"serverAbrStreamingUrl":"https:\\/\\/rr1---sn-sabrtest.googlevideo.com\\/videoplayback?sabr=1"}}\n' > "$outf"
    exit 0 ;;
  *--http3-only*)
    if [ "${MOCK_GV_MODE:-sabr_quic}" = "sabr_quic" ]; then printf '204'; exit 0; fi
    printf '000'; exit 28 ;;
  *https://rr*generate_204*)
    if [ "${MOCK_GV_MODE:-}" = "sni_blackhole" ]; then printf '000'; exit 35; fi
    printf '204'; exit 0 ;;
  *http://rr*generate_204*)
    printf '204'; exit 0 ;;
  *report_error*)
    printf '404'; exit 0 ;;
esac
exit 0
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
export NFQWS_GV_MEDIA_TEST=1 NFQWS_GV_POOL_TEST=1
MOCK_GV_MODE=sabr_quic ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_VIDEO\tsabr_quic')" "SABR-only watch HTML with live H3 emits sabr_quic"
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_POOL_SUM\t4/4\t4/4')" "GGC pool scan checks rr1..rr4 TLS and HTTP/80"
MOCK_GV_MODE=sni_blackhole ctl googlevideo-discovery
assert_contains "$ctl_out" "$(printf 'GOOGLEVIDEO_VIDEO\tsni_blackhole')" "dropped video-SNI TLS with live HTTP/80 emits sni_blackhole"
unset NFQWS_GV_MEDIA_TEST NFQWS_GV_POOL_TEST MOCK_GV_MODE
rm -f "$GOOGLEVIDEO_CACHE_FILE" "$MOCKBIN/ping"

# 6. Adaptive TCP16 uplink timeout + inbound download stream probe (T16_DL)
: > "$SANDBOX/t16dl_helpers.sh"
for tf in _tcp16_measure_uplink _tcp16_download_probe cmd_probe_tcp16; do
  awk -v f="$tf" 'index($0, f "()") == 1 { p = 1 } p { print } p && /^}$/ { p = 0 }' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/t16dl_helpers.sh"
done
awk '/^probe_tool\(\)/,/^}/' "$MODDIR/lib/probe.sh" >> "$SANDBOX/t16dl_helpers.sh"
awk '/^_probe_curl_caps\(\)/,/^}/' "$MODDIR/lib/ctl/probe.sh" >> "$SANDBOX/t16dl_helpers.sh"
printf 'record_tcp16_detection() { :; }\n' >> "$SANDBOX/t16dl_helpers.sh"
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in
  '--help all') printf '  --next\n  --http1.1\n'; exit 0 ;;
  *speed.cloudflare.com/__up*)
    printf '16384\t4096.0\n'; exit 0 ;;
  *speed.cloudflare.com/__down*)
    if [ "${MOCK_T16_DL:-clean}" = "detected" ]; then
      printf '206\t24576\t1000.0\n'; exit 28
    fi
    printf '206\t262144\t800000.0\n'; exit 0 ;;
  *--next*)
    # Assert adaptive budget scaled up above default 6s for slow 4 KB/s uplink
    case "$*" in *"-m 25 "*|*"-m 25"*) ;; *) echo "BAD_ADAPTIVE_M:$*" >&2; exit 95 ;; esac
    printf '200 1\n'
    i=1; while [ "$i" -lt 10 ]; do printf '200 0\n'; i=$((i + 1)); done; exit 0 ;;
esac
printf '0.025'; exit 0
X
chmod 0755 "$MOCKBIN/curl"
t16dl_out=$(MOCK_T16_DL=detected LISTS_DIR="$SANDBOX/t16_lists" STATE_DIR="$SANDBOX" sh -c '. "$1"; cmd_probe_tcp16' _ "$SANDBOX/t16dl_helpers.sh" 2>/dev/null)
assert_contains "$t16dl_out" "$(printf 'T16_DL\tdetected\t24KB')" "inbound download TCP16 stall emits T16_DL detected"
t16dl_clean=$(MOCK_T16_DL=clean LISTS_DIR="$SANDBOX/t16_lists" STATE_DIR="$SANDBOX" sh -c '. "$1"; cmd_probe_tcp16' _ "$SANDBOX/t16dl_helpers.sh" 2>/dev/null)
assert_contains "$t16dl_clean" "$(printf 'T16_DL\tclean\t6400kbps')" "clean download emits T16_DL clean with kbps speed"

# 7. HTTPS positive body markers in probe_attempt (discord / youtube)
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
body=""; prev=""
for a in "$@"; do if [ "$prev" = "-o" ]; then body="$a"; break; fi; prev="$a"; done
if [ -n "$body" ]; then
  case "${MOCK_BODY_MODE:-bad}" in
    bad) printf '%0150d' 0 | sed 's/0/X/g' > "$body" ;;
    dc_ok) printf '<html><title>Discord Login</title>%0140d</html>' 0 > "$body" ;;
  esac
fi
printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://discord.com/login\nHTTP_CODE:200\n'
exit 0
X
chmod 0755 "$MOCKBIN/curl"
assert_eq "fail bad_body" "$(MOCK_BODY_MODE=bad pa_run discord.com/login 3)" "200 OK body >=128B on discord.com without 'discord' marker fails as bad_body"
assert_eq "ok 0" "$(MOCK_BODY_MODE=dc_ok pa_run discord.com/login 3)" "200 OK body on discord.com containing 'discord' passes"

# 8. Inline !domain exclusions in add-domain & lint-lists
printf 'example.net\n!sub.example.net\n' > "$LISTS_DIR/user.list"
printf 'other.org\n' > "$LISTS_DIR/exclude.list"
ctl lint-lists
assert_rc 0 "$ctl_rc" "lint-lists allows valid !domain exclusions in user.list"
ctl add-domain "!sub2.example.net"
assert_rc 0 "$ctl_rc" "add-domain accepts !domain prefix"
assert_contains "$(cat "$LISTS_DIR/user.list")" "!sub2.example.net" "add-domain writes !sub2.example.net"
printf 'dup.example\n!dup.example\n' > "$LISTS_DIR/user.list"
ctl lint-lists
assert_contains "$ctl_out" "!dup.example" "lint-lists warns on self-conflicting domain and !domain"
printf '!bad.exclude\n' > "$LISTS_DIR/exclude.list"
ctl lint-lists
assert_rc 1 "$ctl_rc" "lint-lists rejects !domain outside user.list"

section "ladon audit: same-origin SPA cutoff & NXDOMAIN DNS_POISON"
# 1. SPA landing <18 KB with freezing same-origin script bundle (/assets/main-AbC.js)
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
echo "PING spa.example (93.184.216.34) 56(84) bytes of data."
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
body=""; prev=""
for a in "$@"; do if [ "$prev" = "-o" ]; then body="$a"; break; fi; prev="$a"; done
case "$*" in
  */assets/main-AbC.js*)
    [ -n "$body" ] && dd if=/dev/zero bs=1024 count=14 of="$body" 2>/dev/null
    printf '\nHTTP_CODE:000\nRecv failure: connection reset\n'
    exit 28 ;;
  *https://spa.example/*)
    if [ -n "$body" ]; then
      printf '<!doctype html><html><head><script src="/assets/main-AbC.js" type="module"></script></head><body><div id="app"></div></body></html>\n' > "$body"
    fi
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://spa.example/\nHTTP_CODE:200\n'
    exit 0 ;;
esac
printf '\nHTTP_CODE:200\n'
exit 0
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
ctl domain-check spa.example
assert_rc 0 "$ctl_rc" "domain-check succeeds on SPA shell + freezing script bundle"
assert_contains "$ctl_out" "$(printf 'ASSET\tfreeze\t/assets/main-AbC.js\t14336')" "same-origin <script> cut after 14 KB emits ASSET freeze"

# 2. Redirected HTML / -> /en/app with relative static/bundle.js stalled at 24 KB
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
body=""; prev=""
for a in "$@"; do if [ "$prev" = "-o" ]; then body="$a"; break; fi; prev="$a"; done
case "$*" in
  */en/static/bundle.js*)
    [ -n "$body" ] && dd if=/dev/zero bs=1024 count=24 of="$body" 2>/dev/null
    printf '\nHTTP_CODE:000\n'
    exit 18 ;;
  *https://spa-redir.example/*)
    if [ -n "$body" ]; then
      printf '<html><head><link rel="stylesheet" href="static/css.css"><script src="static/bundle.js"></script></head></html>\n' > "$body"
    fi
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://spa-redir.example/en/app\nHTTP_CODE:200\n'
    exit 0 ;;
esac
printf '\nHTTP_CODE:200\n'
exit 0
X
chmod 0755 "$MOCKBIN/curl"
ctl domain-check spa-redir.example
assert_contains "$ctl_out" "$(printf 'ASSET\tlate_freeze\t/en/static/bundle.js\t24576')" "redirected SPA relative bundle stalled at 24 KB emits ASSET late_freeze"

# 3. 404 or 0-byte stylesheet failure must NOT false-positive as ASSET freeze
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
body=""; prev=""
for a in "$@"; do if [ "$prev" = "-o" ]; then body="$a"; break; fi; prev="$a"; done
case "$*" in
  */assets/missing.css*)
    : > "$body"
    printf '\nHTTP_CODE:000\n'
    exit 28 ;;
  *https://spa-clean.example/*)
    if [ -n "$body" ]; then
      printf '<html><head><link rel="stylesheet" href="/assets/missing.css"></head></html>\n' > "$body"
    fi
    printf '\nREDIRECT_URL:\nEFFECTIVE_URL:https://spa-clean.example/\nHTTP_CODE:200\n'
    exit 0 ;;
esac
printf '\nHTTP_CODE:200\n'
exit 0
X
chmod 0755 "$MOCKBIN/curl"
ctl domain-check spa-clean.example
if printf '%s\n' "$ctl_out" | grep -q '^ASSET	\(freeze\|late_freeze\|cutoff\)'; then
  _fail "0-byte asset timeout must not emit ASSET freeze/cutoff"
else
  _ok "0-byte asset timeout stays clean without false cutoff"
fi

# 4. NXDOMAIN / dns_fail + valid DoH emits DNS_POISON; offline DoH stays silent
cat > "$MOCKBIN/ping" <<'X'
#!/bin/sh
exit 1
X
cat > "$MOCKBIN/curl" <<'X'
#!/bin/sh
case "$*" in *--version*|*--help*) exit 0 ;; esac
case "$*" in
  *dns-query*|*dns.google/resolve*)
    if [ "${MOCK_DOH_ONLINE:-1}" = "1" ]; then
      printf '{"Answer":[{"type":1,"data":"93.184.216.34"}]}\n'
      exit 0
    fi
    exit 6 ;;
esac
printf '\nREDIRECT_URL:\nEFFECTIVE_URL:\nHTTP_CODE:000\nCould not resolve host\n'
exit 6
X
chmod 0755 "$MOCKBIN/ping" "$MOCKBIN/curl"
MOCK_DOH_ONLINE=1 ctl domain-check poisoned.example
assert_contains "$ctl_out" "$(printf 'DNS_POISON\t93.184.216.34')" "NXDOMAIN + live DoH A record emits DNS_POISON"
assert_contains "$ctl_out" "$(printf 'REAL_IP\t93.184.216.34')" "NXDOMAIN + live DoH A record emits REAL_IP"
MOCK_DOH_ONLINE=0 ctl domain-check offline.example
if printf '%s\n' "$ctl_out" | grep -q '^DNS_POISON'; then
  _fail "offline DoH failure must not emit DNS_POISON"
else
  _ok "offline DoH failure stays silent on DNS_POISON"
fi

section "Optimization parity: list-apps check and lazy ctl paths"
rm -f "$STATE_DIR/apps_cache.json" "$STATE_DIR/apps_cache.json.version"
ctl list-apps check
assert_rc 0 "$ctl_rc" "list-apps check exits 0 when cache is absent"
assert_eq "stale" "$(printf '%s' "$ctl_out" | tr -d '\r\n')" "list-apps check reports stale without valid cache"
printf '[{"pkg":"org.test","name":"Test"}]\n' > "$STATE_DIR/apps_cache.json"
printf '2\n' > "$STATE_DIR/apps_cache.json.version"
ctl list-apps check
assert_rc 0 "$ctl_rc" "list-apps check exits 0 with warm valid cache"
assert_match "$ctl_out" '^valid:[0-9]+' "list-apps check returns valid:<sig> when cache is fresh"
rm -f "$STATE_DIR/apps_cache.json" "$STATE_DIR/apps_cache.json.version"

section "Code review v3.3.2 regressions"
# 1. tr_vodafone and every shipped preset pass conf_trusted_paths_ok; tr_vodafone validates cleanly
bad_trusted=""
for sf in "$MODDIR/defaults/nfqws2.conf" "$MODDIR"/strategies/*.conf; do
  if ! conf_trusted_paths_ok "$sf" >/dev/null 2>&1; then
    bad_trusted="$bad_trusted ${sf##*/}"
  fi
done
assert_eq "" "$(printf '%s' "$bad_trusted" | sed 's/^ *//')" "every shipped strategy config passes conf_trusted_paths_ok"
ctl set-strategy tr_vodafone
assert_rc 0 "$ctl_rc" "tr_vodafone can be selected via set-strategy"
ctl lint
assert_rc 0 "$ctl_rc" "tr_vodafone passes ctl lint"

# 2. set-strategy restart does not pass validation-only NFQWS_VALIDATE_ALL ipset args into runtime
conf_reset
printf '# empty comments only\n' > "$LISTS_DIR/ipset.list"
svc start >/dev/null 2>&1 || true
rm -f "$MOCK_NFQWS_ARGS_FILE"
ctl set-strategy default restart >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "set-strategy default restart succeeds with empty ipset.list"
live_argv=$(cat "$MOCK_NFQWS_ARGS_FILE" 2>/dev/null || true)
assert_not_contains "$live_argv" "--dry-run" "MOCK_NFQWS_ARGS_FILE captured live daemon launch argv"
assert_not_contains "$live_argv" "--ipset=" "set-strategy restart omits --ipset when ipset.list is empty"
assert_not_contains "$(cat "$ARGS_FILE" 2>/dev/null || true)" "--ipset=" "ARGS_FILE omits --ipset when ipset.list is empty"
svc stop >/dev/null 2>&1 || true
cp -f "$MODDIR/defaults/lists/ipset.list" "$LISTS_DIR/ipset.list" 2>/dev/null || true

# 3. add-domain logs multiple domains accurately instead of mistaking $3 for a list name
: > "$CONFDIR/logs/service.log"
ctl add-domain multi1.example multi2.example >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "add-domain accepts multiple domains"
assert_contains "$(cat "$CONFDIR/logs/service.log")" "added domain multi1.example multi2.example" "add-domain log preserves multiple domains accurately"
assert_not_contains "$(cat "$CONFDIR/logs/service.log")" "to multi2.example" "add-domain log does not format second domain as target list"

# 4. backup-create / backup-restore preserves quic_unsupported.list
_qu_orig=""
[ -f "$LISTS_DIR/quic_unsupported.list" ] && _qu_orig=$(cat "$LISTS_DIR/quic_unsupported.list")
printf 'quic-test-host.example\n' >> "$LISTS_DIR/quic_unsupported.list"
ctl backup-create "$(b64 '{}')"
assert_rc 0 "$ctl_rc" "backup-create succeeds with modified quic_unsupported.list"
_qu_bak=$(printf '%s' "$ctl_out" | cut -f1)
: > "$LISTS_DIR/quic_unsupported.list"
ctl backup-restore "$_qu_bak" >/dev/null 2>&1
assert_rc 0 "$ctl_rc" "backup-restore restores archive with quic_unsupported.list"
assert_contains "$(cat "$LISTS_DIR/quic_unsupported.list")" "quic-test-host.example" "quic_unsupported.list survives backup/restore"
printf '%s' "$_qu_orig" > "$LISTS_DIR/quic_unsupported.list"

# 5. doctor leaves unset TCP_PORTS/UDP_PORTS unset and accounts for WL_PAUSE in netwatch check
. "$MODDIR/lib/ctl/core.sh"
. "$MODDIR/lib/ctl/lint.sh"
unset TCP_PORTS UDP_PORTS WATCHDOG HOME_WIFI NET_STRATEGY VPN_PAUSE WL_PAUSE
WL_PAUSE=1 WATCHDOG=0 HOME_WIFI=0 NET_STRATEGY=0 VPN_PAUSE=0
cmd_doctor > "$SANDBOX/doc.out" 2>/dev/null || true
_doc_wl=$(cat "$SANDBOX/doc.out" 2>/dev/null || true)
assert_eq "unset" "${TCP_PORTS+set}${TCP_PORTS:-unset}" "cmd_doctor does not mutate unset TCP_PORTS"
assert_eq "unset" "${UDP_PORTS+set}${UDP_PORTS:-unset}" "cmd_doctor does not mutate unset UDP_PORTS"
assert_not_contains "$_doc_wl" "выключен вместе с контролем работы" "cmd_doctor does not claim netwatch is off when WL_PAUSE=1"
assert_not_contains "$_doc_wl" "off together with the watchdog" "cmd_doctor EN string respects WL_PAUSE=1 for netwatch"
rm -f "$SANDBOX/doc.out"
load_conf >/dev/null 2>&1

harness_finish
