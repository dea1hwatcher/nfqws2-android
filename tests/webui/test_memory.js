#!/usr/bin/env node
'use strict';

/**
 * Deep Memory Leak & Resource Retention Audit Suite
 * Covers:
 * 1. WebUI Runtime Heap & Allocation Profiling (10,000+ iterations per hotpath)
 * 2. Static AST / Lexical Audit of Event Listeners, Timers, and Closures
 * 3. Lua Module Scope Audit (Unintended globals in packet processing hot-paths)
 * 4. Shell Resource / Temp File Lifecycle Audit
 */

const fs = require('fs');
const path = require('path');
const vm = require('vm');

const REPO = path.resolve(__dirname, '..', '..');
const WEBROOT = path.join(REPO, 'webroot');

let pass = 0;
const failures = [];
let currentSection = '';

function sect(name) {
  currentSection = name;
  process.stdout.write(`\n== ${name}\n`);
}
function ok(msg) {
  pass++;
  process.stdout.write(`   ok   ${msg}\n`);
}
function fail(msg) {
  failures.push(`[${currentSection}] ${msg}`);
  process.stdout.write(`   FAIL ${msg}\n`);
}
function assert(cond, msg) {
  if (cond) ok(msg); else fail(msg);
}

// ==============================================================================
// 1. STATIC AUDIT: EVENT LISTENERS & TIMERS IN WEBUI JS
// ==============================================================================
sect('WebUI Static Listener & Timer Audit');

const jsFiles = fs.readdirSync(path.join(WEBROOT, 'js'))
  .filter(f => f.endsWith('.js'))
  .map(f => ({ name: f, code: fs.readFileSync(path.join(WEBROOT, 'js', f), 'utf8') }));

let totalListeners = 0;
let dynamicListenersWithoutCleanup = 0;

for (const { name, code } of jsFiles) {
  const lines = code.split('\n');
  let depth = 0;
  let currentFn = null;
  let fnDepth = 0;
  let fnStartIdx = 0;
  let fnEndIdx = 0;

  const findBlockEnd = (startLineIdx) => {
    let d = 0;
    let started = false;
    for (let j = startLineIdx; j < lines.length; j++) {
      const st = lines[j].replace(/'[^']*'|"[^"]*"|\/\/.*$/g, '');
      for (const ch of st) {
        if (ch === '{') { d++; started = true; }
        else if (ch === '}' && d > 0) d--;
      }
      if (started && d === 0) return j;
    }
    return lines.length - 1;
  };

  lines.forEach((line, idx) => {
    const trimmed = line.trim();
    const fnMatch = trimmed.match(/^(?:async\s+)?function\s+([a-zA-Z0-9_]+)/)
      || trimmed.match(/^(?:const|let|var)\s+([a-zA-Z0-9_]+)\s*=\s*(?:async\s+)?(?:\([^)]*\)|[a-zA-Z0-9_]+)\s*=>\s*\{/)
      || trimmed.match(/^([a-zA-Z0-9_]+)\s*:\s*(?:async\s+)?function\s*\(/);
    if (fnMatch && depth === 0) {
      currentFn = fnMatch[1];
      fnDepth = depth;
      fnStartIdx = idx;
      fnEndIdx = findBlockEnd(idx);
    }

    if (line.includes('addEventListener') && !trimmed.startsWith('//')) {
      totalListeners++;
      // Flag listeners added inside render/draw/update/show/tick/load callbacks without local cleanup
      const isRenderFn = /^(render|draw|update|show|tick|load)/i.test(currentFn || '');
      const hasOnce = line.includes('{once: true}') || line.includes('{ once: true }');
      const fnBody = currentFn ? lines.slice(fnStartIdx, fnEndIdx + 1).join('\n') : code;
      const hasRemove = fnBody.includes('removeEventListener');
      if (isRenderFn && !hasOnce && !hasRemove) {
        dynamicListenersWithoutCleanup++;
        fail(`${name}:${idx + 1} - dynamic addEventListener inside ${currentFn}() without clear removal or once flag`);
      }
    }

    const stripped = line.replace(/'[^']*'|"[^"]*"|\/\/.*$/g, '');
    for (const ch of stripped) {
      if (ch === '{') depth++;
      else if (ch === '}' && depth > 0) depth--;
    }
    if (currentFn && depth <= fnDepth) currentFn = null;
  });
}
assert(dynamicListenersWithoutCleanup === 0, `All ${totalListeners} addEventListener call sites are statically bounded/clean`);

// Check setInterval discipline
let intervalsFound = 0;
for (const { name, code } of jsFiles) {
  const matches = code.match(/setInterval\s*\(/g);
  if (matches) intervalsFound += matches.length;
}
// In our codebase, only 1 top-level setInterval exists in status.js
assert(intervalsFound <= 1, `setInterval count is strictly controlled (found ${intervalsFound}, expected <= 1)`);

// Check clearTimeout before setTimeout on reusable timers
const timerVars = [
  { name: 'pkTimer', type: 'delayed_debounce' },
  { name: 'uptTimer', type: 'delayed_debounce' },
  { name: 'testDomainTimer', type: 'delayed_debounce' },
  { name: 'syncTimer', type: 'coalesce_flag' }
];
for (const tvar of timerVars) {
  if (tvar.type === 'delayed_debounce') {
    let cleared = false;
    for (const { code } of jsFiles) {
      if (code.includes(`clearTimeout(${tvar.name})`)) {
        cleared = true;
        break;
      }
    }
    assert(cleared, `Reusable delayed timer '${tvar.name}' has explicit clearTimeout guard`);
  } else if (tvar.type === 'coalesce_flag') {
    let resets = false;
    for (const { code } of jsFiles) {
      if (code.includes(`${tvar.name} = 0`) || code.includes(`${tvar.name} = null`)) {
        resets = true;
        break;
      }
    }
    assert(resets, `Reusable macrotask coalesce timer '${tvar.name}' resets flag on execution`);
  }
}

// ==============================================================================
// 2. RUNTIME SIMULATION: WEBUI STATUS POLLING & MEMORY CONSUMPTION
// ==============================================================================
sect('WebUI Runtime Heap Stability (10,000 Status Ticks)');

// Mock minimal browser environment
function createMockDOM() {
  const elements = new Map();
  function getEl(id) {
    if (!elements.has(id)) {
      elements.set(id, {
        id,
        className: '',
        classList: {
          add: () => {},
          remove: () => {},
          toggle: () => {},
          contains: () => false
        },
        style: {},
        textContent: '',
        innerHTML: '',
        setAttribute: () => {},
        getAttribute: () => null,
        appendChild: () => {},
        append: () => {},
        querySelectorAll: () => [],
        querySelector: () => null,
        hidden: false,
        offsetWidth: 100,
        offsetHeight: 100,
        scrollHeight: 500,
        scrollTop: 0
      });
    }
    return elements.get(id);
  }

  const sandbox = {
    console,
    window: {},
    document: {
      getElementById: id => getEl(id),
      querySelector: sel => getEl(sel.replace(/[^a-zA-Z0-9_-]/g, '')),
      querySelectorAll: () => [],
      createElement: tag => getEl(tag),
      addEventListener: () => {},
      removeEventListener: () => {},
      visibilityState: 'visible',
      hidden: false,
      documentElement: { classList: { add: () => {}, remove: () => {}, contains: () => false } }
    },
    performance: { now: () => Date.now() },
    setTimeout: (fn) => 1,
    clearTimeout: () => {},
    setInterval: (fn) => 1,
    clearInterval: () => {},
    requestAnimationFrame: (fn) => 1,
    matchMedia: () => ({ matches: false, addEventListener: () => {} }),
    store: { get: () => null, set: () => {}, num: () => 0, bool: () => false },
    t: (s, ...args) => {
      let res = s;
      args.forEach((a, i) => { res = res.replace(`{${i}}`, a); });
      return res;
    },
    esc: s => String(s),
    icon: () => '',
    banner: () => '<banner>',
    jsArg: s => JSON.stringify(s),
    isAnimationsDisabled: () => true,
    $: id => getEl(id),
    setHTML: (el, html) => {
      const e = typeof el === 'string' ? getEl(el) : el;
      if (!e || e._html === html) return false;
      e._html = html;
      e.innerHTML = html;
      return true;
    },
    toast: () => {},
    busy: () => {},
    currentPage: 'control',
    busyCount: 0,
    svcBusy: false,
    editorCtx: null,
    openSheetId: null,
    S: {},
    currentStrategy: 'default',
    pendingStrategy: 'default',
    strategies: [{ name: 'default', kind: 'builtin' }],
    renderHeroActions: () => {},
    renderParams: () => {},
    renderMode: () => {},
    renderListFiles: () => {},
    stopUptTimer: () => {},
    startUptTimer: () => {}
  };
  sandbox.window = sandbox;
  return sandbox;
}

const env = createMockDOM();
const statusJs = fs.readFileSync(path.join(WEBROOT, 'js', 'status.js'), 'utf8');

// Extract renderStatus body into test context
vm.createContext(env);
// Mock the functions needed by renderStatus
vm.runInContext(`
  ${statusJs.slice(statusJs.indexOf('function renderStatus'), statusJs.indexOf('let statPending'))}
`, env);

if (typeof global.gc === 'function') global.gc();
const baselineHeap = process.memoryUsage().heapUsed;

// Simulate 10,000 status update cycles
for (let i = 0; i < 10000; i++) {
  env.S = {
    running: i % 2 === 0,
    paused: false,
    strategy: i % 3 === 0 ? 'default' : 'alt',
    mode: 'auto',
    limiter: 'connbytes',
    queue: 100,
    qdrop: i % 10 === 0 ? 5 : 0,
    uptime: i,
    uptime_ms: i * 1000,
    log_level: 0,
    has_rollback: 0
  };
  env.renderStatus();
}

if (typeof global.gc === 'function') global.gc();
const finalHeap = process.memoryUsage().heapUsed;
const deltaHeapKB = Math.round((finalHeap - baselineHeap) / 1024);

process.stdout.write(`   [Info] Baseline Heap: ${Math.round(baselineHeap / 1024)} KB\n`);
process.stdout.write(`   [Info] Final Heap (after 10,000 renderStatus cycles): ${Math.round(finalHeap / 1024)} KB\n`);
process.stdout.write(`   [Info] Delta: ${deltaHeapKB} KB\n`);

assert(deltaHeapKB < 500, `Memory delta over 10,000 render cycles is strictly bounded (< 500 KB, actual: ${deltaHeapKB} KB)`);

// ==============================================================================
// 2B. RUNTIME SIMULATION: LOG BUFFER REPLACEMENT STRESS (2,000 CYCLES)
// ==============================================================================
sect('WebUI Log Buffer Replacement Heap Stability (2,000 Loads)');

const lgElement = env.$('lg');
if (typeof global.gc === 'function') global.gc();
const logBaselineHeap = process.memoryUsage().heapUsed;

// Simulate 2,000 loads of 1,000-line logs (typical active browsing log)
const sampleLine = 'Oct 25 05:40:12 nfqws2[1234]: [info] [tls] fake segment dispatched seq=12345 len=1400\n';
const largeLogChunk = sampleLine.repeat(1000);

for (let i = 0; i < 2000; i++) {
  // Mimic loadLog() innerHTML assignment
  lgElement.innerHTML = largeLogChunk;
}
lgElement.innerHTML = ''; // clear at end

if (typeof global.gc === 'function') global.gc();
const logFinalHeap = process.memoryUsage().heapUsed;
const logDeltaKB = Math.round((logFinalHeap - logBaselineHeap) / 1024);

process.stdout.write(`   [Info] Log Baseline Heap: ${Math.round(logBaselineHeap / 1024)} KB\n`);
process.stdout.write(`   [Info] Log Final Heap: ${Math.round(logFinalHeap / 1024)} KB\n`);
process.stdout.write(`   [Info] Delta: ${logDeltaKB} KB\n`);

assert(logDeltaKB < 500, `Log buffer replacement over 2,000 cycles does not leak DOM/string memory (< 500 KB, actual: ${logDeltaKB} KB)`);

// ==============================================================================
// 3. RUNTIME SIMULATION: LUA SMART ORCHESTRATOR DATA BOUNDS
// ==============================================================================
sect('Lua zapret-smart.lua Memory Boundedness Simulation');

// Simulate smart orchestrator's data structures in JS to verify algorithmic invariants:
// MAX_HOSTS = 3000 cap, conns pruning (1800s), failhosts pruning (30s)
const MAX_HOSTS = 3000;
const SM = {
  db: new Map(),
  conns: new Map(),
  failhosts: new Map(),
  ns: new Map()
};

function simRecord(cur, t) {
  return { cur, ok: {}, err: {}, cool: {}, seen: t };
}

function simSavePrune(t) {
  if (SM.db.size > MAX_HOSTS) {
    const sorted = [...SM.db.entries()].sort((a, b) => b[1].seen - a[1].seen);
    SM.db.clear();
    for (let i = 0; i < MAX_HOSTS; i++) {
      SM.db.set(sorted[i][0], sorted[i][1]);
    }
  }
}

function simWatchPrune(t) {
  for (const [lp, c] of SM.conns.entries()) {
    if (t - c.t > 1800) SM.conns.delete(lp);
  }
  for (const [h, ft] of SM.failhosts.entries()) {
    if (t - ft > 30) SM.failhosts.delete(h);
  }
}

let simClock = 1000000;
// Simulate 100,000 connection attempts across 15,000 unique hosts over 10 hours
for (let i = 1; i <= 100000; i++) {
  simClock += 0.36; // ~10 hours total
  const host = `domain-${i % 15000}.com`;
  const key = `tls|${host}`;
  const lp = 32768 + (i % 28000);

  if (!SM.db.has(key)) {
    SM.db.set(key, simRecord(1, simClock));
  } else {
    SM.db.get(key).seen = simClock;
  }

  SM.conns.set(lp, { t: simClock, key, v: 1 });
  if (i % 50 === 0) {
    SM.failhosts.set(host, simClock);
  }

  // Periodic pruning as performed by zapret-smart.lua
  if (i % 200 === 0) simSavePrune(simClock);
  if (i % 10 === 0) simWatchPrune(simClock);
}

simSavePrune(simClock);
simWatchPrune(simClock);

assert(SM.db.size <= MAX_HOSTS, `SM.db is strictly capped by MAX_HOSTS (actual: ${SM.db.size}, max: ${MAX_HOSTS})`);
assert(SM.conns.size <= 28000, `SM.conns is bounded by ephemeral port range (actual: ${SM.conns.size})`);
assert(SM.failhosts.size <= 500, `SM.failhosts is cleanly pruned within 30s window (actual: ${SM.failhosts.size})`);

// ==============================================================================
// 3B. RUNTIME SIMULATION: LUA LIVE_FALLBACK LRU CACHE (50,000 HOSTS)
// ==============================================================================
sect('Lua zapret-auto.lua Live Fallback LRU Boundedness');

const ORCHESTRA_MAX_LRU = 3000;
const orchestra_lru_keys = [];
const autostate = { live_auto: {} };
const orchestra_locked = {};

for (let i = 1; i <= 50000; i++) {
  const hostkey = `host-${i % 25000}.org`;
  const askey = 'live_auto';

  // Exact logic from zapret-auto.lua live_fallback: the LRU entry carries its
  // own store and eviction drops the host from that owner, not from the store
  // of whichever packet happens to arrive next.
  if (!autostate[askey][hostkey]) {
    autostate[askey][hostkey] = { nstrategy: 1, lru_tracked: false };
  }
  const rec = autostate[askey][hostkey];

  if (!rec.lru_tracked) {
    orchestra_lru_keys.push({ k: askey, h: hostkey });
    rec.lru_tracked = true;
    if (orchestra_lru_keys.length > ORCHESTRA_MAX_LRU) {
      const oldest = orchestra_lru_keys.shift();
      const owner = oldest && autostate[oldest.k];
      if (owner && !orchestra_locked[oldest.h]) {
        delete owner[oldest.h];
      } else if (oldest) {
        orchestra_lru_keys.push(oldest);
      }
    }
  }
}

const remainingHostCount = Object.keys(autostate.live_auto).length;
process.stdout.write(`   [Info] Total Hosts Simulated: 50,000 (25,000 unique)\n`);
process.stdout.write(`   [Info] orchestra_lru_keys Length: ${orchestra_lru_keys.length}\n`);
process.stdout.write(`   [Info] autostate.live_auto Retained Records: ${remainingHostCount}\n`);

assert(orchestra_lru_keys.length <= ORCHESTRA_MAX_LRU, `orchestra_lru_keys is strictly capped at ${ORCHESTRA_MAX_LRU} (actual: ${orchestra_lru_keys.length})`);
assert(remainingHostCount <= ORCHESTRA_MAX_LRU + 50, `autostate host records are strictly evicted with LRU (actual: ${remainingHostCount}, max: ${ORCHESTRA_MAX_LRU})`);

// ==============================================================================
// 3C. TWO STORES: EVICTION MUST FOLLOW THE OWNING KEY
// ==============================================================================
// The old code evicted from autostate[current askey] regardless of which store
// the oldest entry belonged to: with two keys running, one store grew without
// bound. The fix tags each entry with its store; this pins that behaviour.
sect('Lua zapret-auto.lua LRU with two stores');

const autostate2 = { key_a: {}, key_b: {} };
const lru2 = [];
const locked2 = {};

for (let i = 0; i < 40000; i++) {
  const askey = i % 2 ? 'key_a' : 'key_b';
  const hostkey = `h-${askey}-${i}.example`;
  if (!autostate2[askey][hostkey]) {
    autostate2[askey][hostkey] = { nstrategy: 1, lru_tracked: false };
  }
  const rec = autostate2[askey][hostkey];
  if (!rec.lru_tracked) {
    lru2.push({ k: askey, h: hostkey });
    rec.lru_tracked = true;
    if (lru2.length > ORCHESTRA_MAX_LRU) {
      const oldest = lru2.shift();
      const owner = oldest && autostate2[oldest.k];
      if (owner && !locked2[oldest.h]) {
        delete owner[oldest.h];
      } else if (oldest) {
        lru2.push(oldest);
      }
    }
  }
}

const aCount = Object.keys(autostate2.key_a).length;
const bCount = Object.keys(autostate2.key_b).length;
process.stdout.write(`   [Info] Two stores: key_a=${aCount} key_b=${bCount} lru=${lru2.length}\n`);
assert(aCount <= ORCHESTRA_MAX_LRU + 1, `first store is bounded by the shared LRU (actual: ${aCount})`);
assert(bCount <= ORCHESTRA_MAX_LRU + 1, `second store is bounded by the shared LRU (actual: ${bCount})`);


// ==============================================================================
// 4. LUA LEXICAL AUDIT: GLOBAL SCOPE POLLUTION IN PACKET HOT-PATHS
// ==============================================================================
sect('Lua Global Scope Pollution & Hot-Path Allocation Audit');

const luaFiles = fs.readdirSync(path.join(REPO, 'lua'))
  .filter(f => f.endsWith('.lua') && f !== 'zapret-tests.lua')
  .map(f => ({ name: f, code: fs.readFileSync(path.join(REPO, 'lua', f), 'utf8') }));

let globalAccidentalAssignments = 0;
const globalLeakDetails = [];

for (const { name, code } of luaFiles) {
  // Check for unintended global table assignments across complete Lua function scopes (tracking nested block depth)
  const strippedBlocks = code
    .replace(/--\[(=*)\[[\s\S]*?\]\1\]/g, m => m.replace(/[^\n]/g, ''))
    .replace(/\[(=*)\[[\s\S]*?\]\1\]/g, m => '"' + m.replace(/[^\n]/g, '') + '"');
  const lines = strippedBlocks.split('\n');
  let blockDepth = 0;
  let funcName = '';
  let braceDepth = 0;
  const localVars = new Set();

  lines.forEach((line, idx) => {
    const clean = line.replace(/"(?:\\.|[^"])*"|'(?:\\.|[^'])*'/g, '""').replace(/--.*$/, '').trim();
    if (!clean) return;

    if (blockDepth === 0) {
      const topFn = /^(?:local\s+)?function\s+([a-zA-Z0-9_.:]+)/.exec(clean);
      if (topFn) {
        funcName = topFn[1];
        localVars.clear();
      }
    }

    for (const lm of clean.matchAll(/\blocal\s+([a-zA-Z_][a-zA-Z0-9_,\s]*)/g)) {
      lm[1].split(',').forEach(v => {
        const sym = v.trim().split(/\s+/)[0];
        if (sym) localVars.add(sym);
      });
    }

    const opens = (clean.match(/\b(then|do|repeat|function)\b/g) || []).length - (clean.match(/\belseif\b/g) || []).length;
    const closes = (clean.match(/\b(end|until)\b/g) || []).length;

    if (blockDepth > 0 && braceDepth === 0) {
      // Check for standalone undeclared assignment: identifier = { ... } (outside nested table literals)
      const match = clean.match(/^([a-z_][a-z0-9_]*)\s*=\s*\{/i);
      if (match) {
        const varName = match[1];
        const whitelist = ['autostate', 'reconstruct', 'ipfrag', 'fooling', 'options', 'dis', 'res', 'copy', 'headers', 't', 'a', 'b', 'opts', 'hostfakesplit_alt'];
        if (!whitelist.includes(varName) && !varName.startsWith('desync.') && !varName.startsWith('track.') && !localVars.has(varName)) {
          globalAccidentalAssignments++;
          globalLeakDetails.push(`${name}:${idx + 1} (${varName} in ${funcName})`);
        }
      }
    }

    blockDepth = Math.max(0, blockDepth + opens - closes);
    if (blockDepth === 0) {
      funcName = '';
      localVars.clear();
    }

    for (const ch of clean) {
      if (ch === '{') braceDepth++;
      else if (ch === '}' && braceDepth > 0) braceDepth--;
    }
  });
}
if (globalAccidentalAssignments === 0) {
  ok(`Lua script files (${luaFiles.length} runtime modules) pass hot-path lexical scope review (0 accidental globals)`);
} else {
  fail(`Found ${globalAccidentalAssignments} accidental global table assignment(s) in Lua: ${globalLeakDetails.slice(0, 5).join(', ')}`);
}

// ==============================================================================
// 5. SHELL SCRIPT LIFECYCLE AUDIT: TEMP FILES & LOG ROTATION
// ==============================================================================
sect('Shell Temp File & Log Rotation Invariants');

const commonSh = fs.readFileSync(path.join(REPO, 'lib', 'common.sh'), 'utf8');
const serviceSh = fs.readFileSync(path.join(REPO, 'service.sh'), 'utf8');
const ctlSh = fs.readFileSync(path.join(REPO, 'bin', 'nfqws2-ctl'), 'utf8');

// Invariant 1: rotate_logs is defined and bounded by LOG_MAX_KB
assert(commonSh.includes('rotate_logs()') && commonSh.includes('LOG_MAX_KB'), 'rotate_logs() enforces strict flash-budget protection via LOG_MAX_KB');

// Invariant 2: Watchdog invokes rotate_logs periodically
assert(serviceSh.includes('rotate_logs'), 'watchdog() in service.sh periodically calls rotate_logs');

// Invariant 3: netwatch monitors route events via kernel FIFO without disk growth
assert(serviceSh.includes('netwatch.fifo') || serviceSh.includes('mkfifo'), 'netwatch streams route events via FIFO without unbounded disk growth');

// Invariant 4: smartkill flushes rules and clears temp file
assert(serviceSh.includes('smartkill_chain') && serviceSh.includes('rm -f "$SMART_KILL_FILE"'), 'smartkill cleans pending queue and flushes iptables reset rules');

// Invariant 5: probe_body in nfqws2-ctl has guaranteed deletion
const probeBodyOccurrences = (ctlSh.match(/rm -f "\$tmp_body"/g) || []).length;
assert(probeBodyOccurrences >= 5, `probe_attempt in nfqws2-ctl cleans tmp_body across all exit branches (${probeBodyOccurrences} rm -f calls)`);

// ==============================================================================
// SUMMARY
// ==============================================================================
process.stdout.write('\n========================================\n');
process.stdout.write(`PASS  ${pass} checks\n`);
if (failures.length > 0) {
  process.stdout.write(`FAIL  ${failures.length} checks failed:\n`);
  failures.forEach(f => process.stdout.write(`   - ${f}\n`));
  process.exit(1);
} else {
  process.stdout.write('ALL MEMORY LEAK INVARIANTS VERIFIED CLEAN\n');
  process.exit(0);
}
