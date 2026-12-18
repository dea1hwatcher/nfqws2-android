#!/system/bin/sh
# lib/bench.sh — bench
# Parallel strategy bench: private chains, slots, leftover cleanup.
#
# Part of the module shell library: sourced from lib/common.sh, nothing
# here runs on its own.

# ── Parallel strategy bench: naming & cleanup ────────────────────────────
# Benchmark runs private instances with dedicated queues and rules before
# service chains. Cleanup is placed here to guarantee a clean state on stop
# even if bench was interrupted with SIGKILL.
BENCH_CHAIN_OUT="nfqws_bench_out"
BENCH_CHAIN_IN="nfqws_bench_in"
BENCH_SLOTS_MAX=4

bench_slot_stop() { # <i> — stop instance and clean files
  local i="$1" pid w=0
  # Separate line: in `local i="$1" pidf="...$i..."` the shell expands $i before
  # assignment, pointing to the caller's slot instead of the argument.
  local pidf="$STATE_DIR/bench_slot.$i.pid"
  if [ -f "$pidf" ]; then
    pid=$(cat "$pidf" 2>/dev/null)
    case "$pid" in
      ''|0|*[!0-9]*) ;;
      *)
        # Protect against PID reuse: kill only our own instance
        if kill -0 "$pid" 2>/dev/null && pid_is_ours "$pid"; then
          kill -TERM "$pid" 2>/dev/null
          while [ "$w" -lt 10 ]; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2 2>/dev/null || sleep 1
            w=$((w + 1))
          done
          kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
        fi ;;
    esac
    rm -f "$pidf"
  fi
  rm -f "$STATE_DIR/bench_slot.$i.conf" "$STATE_DIR/bench_slot.$i.conf.raw" \
        "$STATE_DIR/bench_slot.$i.log" "$STATE_DIR/bench_slot.$i.ready."*
  return 0
}

bench_chains_down() {
  local C
  for C in iptables ip6tables; do
    [ "$C" = "ip6tables" ] && ! command -v ip6tables >/dev/null 2>&1 && continue
    while $C -w -t mangle -D POSTROUTING -j $BENCH_CHAIN_OUT 2>/dev/null; do :; done
    while $C -w -t mangle -D PREROUTING -j $BENCH_CHAIN_IN 2>/dev/null; do :; done
    $C -w -t mangle -F $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -F $BENCH_CHAIN_IN 2>/dev/null
    $C -w -t mangle -X $BENCH_CHAIN_OUT 2>/dev/null
    $C -w -t mangle -X $BENCH_CHAIN_IN 2>/dev/null
  done
  return 0
}

bench_purge() { # Purge leftover slot instances and iptables chains
  local i=0
  while [ "$i" -lt "$BENCH_SLOTS_MAX" ]; do
    bench_slot_stop "$i"
    i=$((i + 1))
  done
  bench_chains_down
  if [ "${1:-}" != keep_awake ]; then bench_wakelock_release; fi
}

# Return 0 if benchmark left chains or pidfiles behind
bench_leftovers() {
  local i=0 c out
  while [ "$i" -lt "$BENCH_SLOTS_MAX" ]; do
    [ -f "$STATE_DIR/bench_slot.$i.pid" ] && return 0
    i=$((i + 1))
  done
  for c in iptables ip6tables; do
    command -v "$c" >/dev/null 2>&1 || continue
    if command -v "$c-save" >/dev/null 2>&1; then
      out=$("$c-save" -t mangle 2>/dev/null)
      if [ -n "$out" ]; then
        case "$out" in
          *":$BENCH_CHAIN_OUT "*|*":$BENCH_CHAIN_IN "*) return 0 ;;
        esac
        continue
      fi
    fi
    "$c" -w -t mangle -S "$BENCH_CHAIN_OUT" >/dev/null 2>&1 && return 0
    "$c" -w -t mangle -S "$BENCH_CHAIN_IN" >/dev/null 2>&1 && return 0
  done
  return 1
}
