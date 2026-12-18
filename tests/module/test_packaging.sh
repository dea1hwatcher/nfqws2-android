#!/bin/sh
# Packaging tests: the module archive must contain module files only.
#
# Two independent guards are checked, because either one alone is easy to defeat:
#
#   1. tools/build.py packs from an allow-list and then verifies the archive —
#      a path outside the list is an error, not a warning;
#   2. customize.sh deletes the developer directories at install time, in case
#      the archive was built by hand (a plain `zip -r .` from the repo root).
#
# The second guard has to be a deletion rather than an `unzip -x` pattern: in
# unzip `*` does not cross `/`, so `tests/*` only filters the top level and
# `tests/module/*` still lands. The simulation below proves that end to end.
#
# Needs a python 3 interpreter for the builder; skips itself without one.

HERE=$(cd "$(dirname "$0")" && pwd)
TESTS_DIR=$(cd "$HERE/.." && pwd)
REPO_DIR=$(cd "$TESTS_DIR/.." && pwd)
. "$TESTS_DIR/lib/harness.sh"

PY="${NFQWS_TEST_PYTHON:-}"
if [ -z "$PY" ]; then
  for c in python3 python py; do
    if command -v "$c" >/dev/null 2>&1; then PY="$c"; break; fi
  done
fi
if [ -z "$PY" ] && [ -x "$HOME/.workbuddy-ai/binaries/python/versions/3.13.12/python.exe" ]; then
  PY="$HOME/.workbuddy-ai/binaries/python/versions/3.13.12/python.exe"
fi
if [ -z "$PY" ]; then
  printf 'SKIP  no python interpreter found (set NFQWS_TEST_PYTHON)\n'
  exit 0
fi
# tools/ is host-only and deliberately untracked (tests/run.sh enforces it), so
# a fresh checkout has no builder; the suite is about the local packaging aid
if [ ! -f "$REPO_DIR/tools/build.py" ]; then
  printf 'SKIP  tools/build.py is host-only and not present in this checkout\n'
  exit 0
fi

# A bare temp dir rather than sandbox_init(): this suite reads the repository
# directly and does not need the module sandbox. SANDBOX is set so harness_finish
# cleans it up.
SANDBOX=$(mktemp -d "${NFQWS_TEST_TMP:-/tmp}/nfqws2-pack.XXXXXX") || exit 1
SANDBOX=$(cd "$SANDBOX" && pwd)

MODULE_FILES="action.sh boot-completed.sh customize.sh post-fs-data.sh service.sh uninstall.sh module.prop icon.png LICENSE README.md README_EN.md changelog.md"
MODULE_DIRS="META-INF bin $([ -d "$REPO_DIR/binaries" ] && echo binaries) blobs defaults lib lists lua strategies strategy-catalogs system webroot"

# ── builder ───────────────────────────────────────────────────────────────────
section "tools/build.py produces a module-only archive"

OUT="$SANDBOX/module.zip"
"$PY" "$REPO_DIR/tools/build.py" --allow-no-pkglist "$OUT" > "$SANDBOX/build.log" 2>&1
assert_rc 0 $? "the builder exits 0"
assert_file "$OUT" "the archive is created"

if [ -f "$OUT" ]; then
  "$PY" - "$OUT" > "$SANDBOX/tops.txt" <<'PY'
import sys, zipfile
names = zipfile.ZipFile(sys.argv[1]).namelist()
tops = sorted({n.split('/')[0] for n in names})
print('TOPS ' + ' '.join(tops))
print('FILES ' + str(sum(1 for n in names if not n.endswith('/'))))
print('DEVS ' + ' '.join(sorted(n for n in names
      if n.startswith(('tests/', 'tools/', '.workbuddy-ai/', '.git/')))))
print('ZIPS ' + ' '.join(sorted(n for n in names if n.endswith('.zip'))))
PY
  tops=$(sed -n 's/^TOPS //p' "$SANDBOX/tops.txt")
  files=$(sed -n 's/^FILES //p' "$SANDBOX/tops.txt")
  devs=$(sed -n 's/^DEVS //p' "$SANDBOX/tops.txt")
  zips=$(sed -n 's/^ZIPS //p' "$SANDBOX/tops.txt")

  expected=$(printf '%s %s' "$MODULE_FILES" "$MODULE_DIRS" | tr ' ' '\n' | grep -v '^$' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
  assert_eq "$expected" "$tops" "the archive holds exactly the module top level"
  assert_eq "" "$devs" "no developer directory is archived"
  assert_eq "" "$zips" "no nested archive is archived"
  assert_ge "$files" 140 "the archive carries the whole module ($files files)"

  "$PY" - "$OUT" "$REPO_DIR" "$SANDBOX/build.log" <<'PY' > "$SANDBOX/required.txt"
import io, os, sys, zipfile
from pathlib import Path
archive = zipfile.ZipFile(sys.argv[1])
names = set(archive.namelist())
for n in ('module.prop', 'icon.png', 'customize.sh', 'post-fs-data.sh', 'service.sh', 'action.sh', 'boot-completed.sh', 'uninstall.sh',
          'META-INF/com/google/android/update-binary', 'META-INF/com/google/android/updater-script',
          'bin/nfqws2-ctl', 'system/bin/nfqws2-ctl', 'lib/common.sh',
          'lib/core.sh', 'lib/conf.sh', 'lib/fw.sh', 'lib/bench.sh', 'lib/net.sh',
          'lib/probe.sh', 'lib/system.sh',
          'lib/ctl/core.sh', 'lib/ctl/conf.sh', 'lib/ctl/catalog.sh', 'lib/ctl/status.sh',
          'lib/ctl/lint.sh', 'lib/ctl/logs.sh', 'lib/ctl/probe.sh', 'lib/ctl/smart.sh', 'lib/ctl/bench.sh',
          'defaults/nfqws2.conf',
          'webroot/index.html', 'webroot/config.json'):
    print(('OK  ' if n in names else 'MISSING ') + n)
# A development build can skip Java when no SDK is available. The archive
# must never depend on a pre-existing bin/pkglist.jar in the checkout.
if 'bin/pkglist.jar' in names:
    assert archive.namelist().count('bin/pkglist.jar') == 1
    with zipfile.ZipFile(io.BytesIO(archive.read('bin/pkglist.jar'))) as jar:
        dex = jar.read('classes.dex')
    for cls in ('PkgList', 'DotProbe'):
        assert ('Lcom/deathwatcher/' + cls + ';').encode() in dex, cls
elif 'skipping pkglist' not in Path(sys.argv[3]).read_text(errors='replace'):
    print('MISSING bin/pkglist.jar')
if 'bin/pkglist.dex' in names:
    print('MISSING unexpected-bin/pkglist.dex')
if os.path.isdir(os.path.join(sys.argv[2], 'binaries')):
    for abi in ('android-arm', 'android-arm64', 'android-x86', 'android-x86_64'):
        n = 'binaries/%s/nfqws2' % abi
        print(('OK  ' if n in names else 'MISSING ') + n)
PY
  assert_rc 0 $? "generated pkglist.jar contains both Java helpers when built"
  missing=$(grep '^MISSING ' "$SANDBOX/required.txt" | sed 's/^MISSING //' | tr '\n' ' ')
  assert_eq "" "$missing" "every file the installer needs is present"
fi

# ── installer cleanup ─────────────────────────────────────────────────────────
section "customize.sh removes developer directories on install"

# The paths are listed across a line continuation, so match the quoted argument
# rather than the whole command.
assert_contains "$(cat "$REPO_DIR/customize.sh")" '"$MODPATH/tests"' "tests/ is deleted at install time"
assert_contains "$(cat "$REPO_DIR/customize.sh")" '"$MODPATH/tools"' "tools/ is deleted at install time"
assert_contains "$(cat "$REPO_DIR/customize.sh")" '.workbuddy-ai' ".workbuddy-ai/ is deleted at install time"

if command -v unzip >/dev/null 2>&1; then
  # A deliberately naive archive: everything in the repo, exactly what
  # `zip -r` from the root would produce.
  "$PY" - "$REPO_DIR" "$SANDBOX/naive.zip" <<'PY' >/dev/null 2>&1
import os, sys, zipfile
repo, dst = sys.argv[1], sys.argv[2]
z = zipfile.ZipFile(dst, 'w', zipfile.ZIP_DEFLATED)
for root, dirs, files in os.walk(repo):
    dirs[:] = [d for d in dirs if d not in ('.git',)]
    for f in files:
        p = os.path.join(root, f)
        z.write(p, os.path.relpath(p, repo).replace(os.sep, '/'))
z.close()
PY
  assert_file "$SANDBOX/naive.zip" "the naive archive was built"

  MODPATH="$SANDBOX/naive-out"
  mkdir -p "$MODPATH"
  unzip -o "$SANDBOX/naive.zip" -x 'META-INF/*' -d "$MODPATH" >/dev/null 2>&1

  # This is the point of the whole exercise: the `-x` pattern alone does NOT
  # stop nested developer files.
  nested=$(find "$MODPATH/tests" -type f 2>/dev/null | head -1)
  if [ -n "$nested" ]; then
    _ok "unzip -x alone lets nested tests/ through (hence the deletion)"
  else
    _fail "unzip -x filtered nested tests/ — the deletion may be unnecessary, re-check the premise"
  fi

  _cust_clean=$(sed -n '/^rm -rf "\$MODPATH\/tests"/,/^rm -f /p' "$REPO_DIR/customize.sh")
  assert_match "$_cust_clean" '^rm -rf ' "extracted install cleanup block from customize.sh"
  assert_match "$_cust_clean" '\.zip$' "cleanup block stops at .zip removal"
  eval "$_cust_clean"

  left=$(find "$MODPATH" -maxdepth 1 -mindepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
  assert_eq "$expected" "$left" "after cleanup only module entries remain"

  devs=$(find "$MODPATH" \( -path '*/tests/*' -o -path '*/tools/*' -o -path '*/.workbuddy-ai/*' -o -name '*.zip' \) 2>/dev/null | head -3)
  assert_eq "" "$devs" "nothing developer-ish survives the cleanup"
else
  printf '   SKIP  unzip is not available, installer simulation skipped\n'
fi

section "no zapret 1 parameters in zapret2 strategies"
# altorder=1 and fool=ts from zapret 1 ignored by zapret2; migrated to hostfakesplit_alt
assert_eq "" "$(grep -n -- "--lua-desync=[^ ]*:\(altorder\|fool\)=" "$REPO_DIR"/strategies/*.conf)" "no altorder= or fool= in lua-desync"
assert_contains "$(grep -c 'hostfakesplit_alt:' "$REPO_DIR/strategies/smart.conf")" "2" "smart mode: Youtube_circular #8 and eduncey #4 use hostfakesplit_alt"
assert_contains "$(cat "$REPO_DIR/lua/zapret-smart.lua")" "function hostfakesplit_alt(ctx, desync)" "which lives in zapret-smart.lua, loaded with any strategy"

section "CI workflows and customize.sh include META-INF and post-fs-data.sh"
for wf in "$REPO_DIR/.github/workflows/release.yml" "$REPO_DIR/.github/workflows/ci.yml"; do
  [ -f "$wf" ] || continue
  assert_contains "$(cat "$wf")" "META-INF" "${wf##*/} packages META-INF"
  assert_contains "$(cat "$wf")" "post-fs-data.sh" "${wf##*/} packages post-fs-data.sh"
  assert_contains "$(cat "$wf")" "build-pkglist" "${wf##*/} builds pkglist.jar inline in CI"
  assert_contains "$(cat "$wf")" "bin/pkglist" "${wf##*/} verifies bin/pkglist.jar in archive"
done
assert_contains "$(cat "$REPO_DIR/.github/workflows/check.yml")" "build-pkglist.sh" "check.yml verifies PkgList compilation"
assert_contains "$(cat "$REPO_DIR/customize.sh")" "post-fs-data.sh" "customize.sh sets permissions on post-fs-data.sh"

harness_finish
