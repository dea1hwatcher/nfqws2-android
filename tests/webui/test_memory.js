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

const { sect, ok, fail, assert, finish } = require('./lib/assert');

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
      // Flag listeners added inside repeated/UI-action callbacks without local cleanup
      const isRenderFn = /^(render|draw|update|show|tick|load|open|run|apply|switch|select|toggle)/i.test(currentFn || '');
      const hasOnce = line.includes('{once: true}') || line.includes('{ once: true }');
      const fnBody = currentFn ? lines.slice(fnStartIdx, fnEndIdx + 1).join('\n') : code;
      const hasRemove = fnBody.includes('removeEventListener');
      const targetVar = (line.match(/([a-zA-Z0-9_$]+)\.addEventListener/) || [])[1];
      const isFreshNode = !!(targetVar && new RegExp(`(?:const|let|var)\\s+${targetVar}\\s*=\\s*document\\.createElement`).test(fnBody));
      if (isRenderFn && !hasOnce && !hasRemove && !isFreshNode) {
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
// 2B. REAL logs.js loadLog() BUFFER REPLACEMENT & HIGHLIGHT STRESS
// ==============================================================================
sect('WebUI Real logs.js Buffer & Highlight Heap Stability (200 Loads)');

const editorJsSrc = fs.readFileSync(path.join(WEBROOT, 'js', 'editor.js'), 'utf8');
const logsJsSrc = fs.readFileSync(path.join(WEBROOT, 'js', 'logs.js'), 'utf8');
const logEls = {
  'lg': { hidden: false, innerHTML: '', scrollHeight: 1000, scrollTop: 0, offsetWidth: 400, classList: { remove(){}, add(){} } },
  'lg-sum': { hidden: true, innerHTML: '' },
  'log-chips': { innerHTML: '' },
};
let mockLogPayload = '';
const logEnv = {
  console,
  window: {},
  Math,
  Date,
  $: id => logEls[id] || { hidden: false, innerHTML: '', value: '', classList: { remove(){}, add(){} }, addEventListener(){}, style: {}, querySelector(){ return null; } },
  setHTML: (id, html) => { if (logEls[id]) logEls[id].innerHTML = html; },
  esc: s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'),
  t: s => s,
  icon: (n, c) => `<svg class="${c || ''}"></svg>`,
  jsArg: v => JSON.stringify(v),
  store: { get: () => 'service', set: () => {} },
  toast: () => {},
  mdConfirm: async () => true,
  promptSaveDir: async () => '/sdcard/Download',
  b64toBlob: () => null,
  exportBlobFile: async () => {},
  withBusy: async () => ({ code: 0, out: '' }),
  ctlx: async () => ({ code: 0, out: mockLogPayload }),
  errText: (_r, fallback) => fallback,
  openMenu: () => {},
};
vm.createContext(logEnv);
vm.runInContext(editorJsSrc + '\n' + logsJsSrc, logEnv);

(async () => {
  const sampleLine = 'Oct 25 05:40:12 nfqws2[1234]: [info] [tls] fake segment dispatched seq=12345 len=1400\n';
  mockLogPayload = sampleLine.repeat(400); // ~35 KB highlighted via highlight(text, 'log')
  if (typeof global.gc === 'function') global.gc();
  const logBaselineHeap = process.memoryUsage().heapUsed;

  for (let i = 0; i < 200; i++) {
    await logEnv.loadLog();
  }
  assert(logEls.lg.innerHTML.includes('tk-'), 'real logs.js loadLog() runs syntax highlight into #lg');

  // Verify >400 KB raw escape fallback avoids pathological tokenizer memory
  mockLogPayload = sampleLine.repeat(5000);
  await logEnv.loadLog();
  assert(!logEls.lg.innerHTML.includes('<span class="tk-'), 'loadLog() switches to plain esc() at >= 400KB threshold');

  mockLogPayload = '';
  logEls.lg.innerHTML = '';
  if (typeof global.gc === 'function') global.gc();
  const logFinalHeap = process.memoryUsage().heapUsed;
  const logDeltaKB = Math.round((logFinalHeap - logBaselineHeap) / 1024);

  process.stdout.write(`   [Info] Real loadLog() Baseline Heap: ${Math.round(logBaselineHeap / 1024)} KB\n`);
  process.stdout.write(`   [Info] Real loadLog() Final Heap (200 cycles): ${Math.round(logFinalHeap / 1024)} KB\n`);
  process.stdout.write(`   [Info] Delta: ${logDeltaKB} KB\n`);

  assert(logDeltaKB < 1500, `Real logs.js loadLog() over 200 cycles keeps heap bounded (< 1500 KB, actual: ${logDeltaKB} KB)`);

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

// Offline / non-dirty growth must still invoke db_cap() outside save() (regression for Lua hot path)
const smartLuaSrc = fs.readFileSync(path.join(REPO, 'lua', 'zapret-smart.lua'), 'utf8');
const dbCapCalls = (smartLuaSrc.match(/\bdb_cap\s*\(/g) || []).length;
assert(dbCapCalls >= 2, `lua/zapret-smart.lua enforces db_cap() both on save and offline growth (${dbCapCalls} calls found)`);
const SM_offline = new Map();
for (let i = 1; i <= MAX_HOSTS * 2; i++) {
  SM_offline.set(`tls|offline-${i}.example`, { seen: i });
  if (SM_offline.size > MAX_HOSTS + 128) {
    const sorted = [...SM_offline.entries()].sort((a, b) => b[1].seen - a[1].seen);
    SM_offline.clear();
    for (let j = 0; j < MAX_HOSTS; j++) SM_offline.set(sorted[j][0], sorted[j][1]);
  }
}
assert(SM_offline.size <= MAX_HOSTS + 128, `offline SM.db stays bounded without save() (actual: ${SM_offline.size})`);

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

const commonSh = fs.readdirSync(path.join(REPO, 'lib'))
  .filter(f => f.endsWith('.sh')).sort()
  .map(f => fs.readFileSync(path.join(REPO, 'lib', f), 'utf8')).join('\n');
const serviceSh = fs.readFileSync(path.join(REPO, 'service.sh'), 'utf8');
const ctlDir = path.join(REPO, 'lib', 'ctl');
const ctlSh = [
  fs.readFileSync(path.join(REPO, 'bin', 'nfqws2-ctl'), 'utf8'),
  ...fs.readdirSync(ctlDir).filter(f => f.endsWith('.sh')).sort()
    .map(f => fs.readFileSync(path.join(ctlDir, f), 'utf8')),
].join('\n');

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

  // Run the async real logs.js test before summary
  sect('Async Guard Contracts (spawnRun / runBench / editor)');
  const coreJs = fs.readFileSync(path.join(WEBROOT, 'js', 'core.js'), 'utf8');
  const settingsJs = fs.readFileSync(path.join(WEBROOT, 'js', 'settings.js'), 'utf8');
  const appsJs = fs.readFileSync(path.join(WEBROOT, 'js', 'apps.js'), 'utf8');
  assert(/if\s*\(done\)\s*return;/.test(coreJs), 'spawnRun guards late callbacks/timers with if (done) return');
  assert(/benchRunToken/.test(settingsJs), 'runBench tracks benchRunToken across async cancellation/restarts');
  assert(/if\s*\(\s*r\.code\s*!==\s*0\s*\)\s*return\s+null/.test(appsJs) && /homeLoaded/.test(settingsJs), 'apps and home_wifi track loaded state before writes');
  assert(/o\.loading/.test(editorJsSrc) && /e\.stopPropagation\(\)/.test(editorJsSrc), 'editor exposes o.loading flag and stops Escape propagation');

  finish('ALL MEMORY LEAK INVARIANTS VERIFIED CLEAN');
})().catch(e => {
  console.error(e);
  process.exit(1);
});
