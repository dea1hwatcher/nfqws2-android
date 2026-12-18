#!/usr/bin/env node
/**
 * test_dpi.js — Unit tests for ported DPI Detector logic:
 * - Error classification (TLS RST, TLS Alert, Spoof, MITM, Drop, Timeout, ISP Redir)
 * - Row HTML renderers (TCP16, DNS)
 * - Strategy auto-selection logic & heuristic decision engine
 * - Report generator formatting
 */
'use strict';

const fs = require('fs');
const path = require('path');
const vm = require('vm');

const REPO = path.resolve(__dirname, '..', '..');
const TEST_JS = path.join(REPO, 'webroot', 'js', 'test.js');
const SETTINGS_JS = path.join(REPO, 'webroot', 'js', 'settings.js');

const { sect, ok, fail, eq, truthy, finish } = require('./lib/assert');

// Setup sandbox environment simulating WebUI globals
const sandbox = {
  console,
  setTimeout: () => 1,
  clearTimeout: () => {},
  t: (s, ...args) => {
    let r = s;
    for (let i = 0; i < args.length; i++) r = r.split('{' + i + '}').join(args[i]);
    return r;
  },
  esc: str => String(str).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'),
  icon: (name, sz) => `<svg class="${sz}"><use href="#i-${name}"/></svg>`,
  banner: (t, kind, msg) => `<div class="banner ${kind}">${msg}</div>`,
  stat: async () => {},
  setHTML: (id, html) => {},
  ctlx: async () => ({ code: 0, out: '' }),
  errText: (r, fallback) => ((r && r.err || '').trim() || t(fallback)),
  toast: () => {},
  copyText: (text) => { if (sandbox.navigator.clipboard && sandbox.navigator.clipboard.writeText) sandbox.navigator.clipboard.writeText(text); },
  S: { running: true, paused: false },
  currentStrategy: 'default',
  strategyName: s => s,
  jsArg: v => JSON.stringify(String(v == null ? '' : v)),
  onLongPress: () => {},
  document: {
    querySelectorAll: () => [],
    createElement: () => ({ select: () => {}, appendChild: () => {} }),
    body: { appendChild: () => {}, removeChild: () => {} }
  },
  navigator: {},
  $: id => (sandbox._els = sandbox._els || {}, sandbox._els[id] = sandbox._els[id] || { textContent: '', innerHTML: '', hidden: false, disabled: false, dataset: {}, classList: { toggle: () => {}, add: () => {}, remove: () => {} }, insertAdjacentHTML: () => {} })
};

vm.createContext(sandbox);
vm.runInContext(fs.readFileSync(TEST_JS, 'utf8'), sandbox);
vm.runInContext(fs.readFileSync(SETTINGS_JS, 'utf8'), sandbox);

// ── 1. Error classification dictionary ─────────────────────────────────────
sect('DPI error classification');
const probeReason = vm.runInContext('PROBE_REASON', sandbox);
truthy(typeof probeReason === 'object', 'PROBE_REASON dictionary is exported');
eq('TLS RST (сброс ClientHello)', probeReason.tls_rst, 'tls_rst maps to ClientHello reset');
eq('TLS Alert (SNI блок)', probeReason.tls_alert, 'tls_alert maps to SNI block');
eq('Тихий сброс (Drop)', probeReason.drop, 'drop maps to silent TSPU drop');
eq('Заглушка провайдера (RKN)', probeReason.isp_redir, 'isp_redir maps to RKN block page');
eq('WebSocket Gateway заблокирован (ТСПУ)', probeReason.ws_blocked, 'ws_blocked maps to Discord WebSocket block');
eq('Подмена сертификата (MITM)', probeReason.tls_mitm, 'tls_mitm maps to MITM');
eq('Сертификат УЦ Минцифры (RU CA)', probeReason.ru_ca, 'ru_ca maps to Russian Trusted CA');
eq('Некорректный ответ HTTP', probeReason.not_http, 'not_http maps to non-HTTP response');
eq('Блокировка протокола TLS', probeReason.tls_block, 'tls_block maps to TLS protocol block');
eq('Несовместимость параметров TLS', probeReason.peer_incompat, 'peer_incompat maps to peer incompatibility');
eq('Подмена ответа (Spoof)', probeReason.tls_spoof, 'tls_spoof maps to response spoof');
eq('Ошибка DNS', probeReason.dns_fail, 'dns_fail maps to DNS failure');

// ── 2. Row renderers ───────────────────────────────────────────────────────
sect('row HTML renderers');
const tcpClean = sandbox.renderTcp16Row(0, 'Cloudflare', '172.67.70.222', 443, 'clean', '42ms');
truthy(tcpClean.includes('status ok') && tcpClean.includes('42ms'), 'TCP16 clean row renders with status ok');

const tcpDetected = sandbox.renderTcp16Row(1, 'Hetzner', '91.98.156.82', 443, 'detected', '16KB');
truthy(tcpDetected.includes('status bad') && tcpDetected.includes('16KB'), 'TCP16 detected row renders with status bad');

const dnsRow = sandbox.renderDnsRow(0, 'Google', '8.8.8.8', 'ok', 'ok', 'ok', 'ok', 'OK');
truthy(dnsRow.includes('status ok') && dnsRow.includes('UDP: OK') && dnsRow.includes('Ответ DNS на порту 853 не проверен'), 'legacy port check cannot establish a DNS response');

const dnsHijacked = sandbox.renderDnsRow(1, 'ISP DNS', '192.168.1.1', 'ok', 'none', 'none', 'stub', 'STUB (198.18.0.5)');
truthy(dnsHijacked.includes('status bad') && dnsHijacked.includes('ПОДМЕНА'), 'DNS substituted row renders with status bad');

const dnsDotBlocked = sandbox.renderDnsRow(2, 'Quad9', '9.9.9.9', 'ok', 'ok', 'fail', 'ok', 'OK');
truthy(dnsDotBlocked.includes('status warn') && dnsDotBlocked.includes('DoT: Сбой'), 'a failed TLS probe does not attribute port filtering');

const dnsFiltered = sandbox.renderDnsRow(3, 'НСДИ', '195.208.4.1', 'ok', 'none', 'none', 'filtered', 'STUB (1.2.3.4)');
truthy(dnsFiltered.includes('ФИЛЬТР') && !dnsFiltered.includes('ПОДМЕНА'), 'lawful filtering is shown but is not called a substitution');

const tcpEarly = sandbox.renderTcp16Row(2, 'OVH', '5.196.63.68', 443, 'early', '8KB');
truthy(tcpEarly.includes('status warn') && tcpEarly.includes('8KB'), 'a session cut before the window keeps its mark and is not a block');

const tcpTls = sandbox.renderTcp16Row(3, 'Oracle', '153.72.114.110', 443, 'tls', '35');
truthy(tcpTls.includes('status warn') && tcpTls.includes('TLS-сбой'), 'a handshake failure is not reported as unreachable');

const dnsMitm = sandbox.renderDnsRow(4, 'Quad9', '9.9.9.9', 'ok', 'ok', 'mitm', 'ok', 'OK');
truthy(dnsMitm.includes('status warn') && dnsMitm.includes('DoT: MITM'), 'a foreign certificate on 853 is named MITM, not blocked');

const dnsNoCa = sandbox.renderDnsRow(5, 'Quad9', '9.9.9.9', 'ok', 'ok', 'no_ca', 'ok', 'OK');
truthy(dnsNoCa.includes('status info') && dnsNoCa.includes('DoT: Нет CA'), 'a missing local CA store is not a finding about the network');

const dotAnswers = ['rutracker.org=192.0.2.1', 'rutor.info=192.0.2.2,192.0.2.3', 'flibusta.is=192.0.2.4'];
const dotRow = sandbox.renderDnsRow(6, 'Example', '-', 'none', 'none', 'answered', 'unknown', '-', undefined, dotAnswers);
truthy(dotRow.includes('DoT: Получены три ответа') && dotRow.includes('rutor.info — 192.0.2.2, 192.0.2.3'), 'verified DoT row exposes answers for each query');
for(const [state, label] of [['no_reply','полный ответ DNS не получен'],['refused','REFUSED'],['invalid','Некорректный ответ DNS'],['nodata','Нет записей A'],['partial','Частично'],['timeout','Timeout']]){
  const row = sandbox.renderDnsRow(7, 'Example', '-', 'none', 'none', state, 'unknown', '-');
  truthy(row.includes('status warn') && row.includes(label), 'DoT verdict is explicit for ' + state);
}
const dotStats = sandbox.dnsStats([{dot:'answered'}, {dot:'partial'}, {dot:'none'}, {dot:'skip'}, {dot:'tls'}, {dot:'ok'}]);
eq(1, dotStats.dotAnswered, 'legacy handshakes do not count as DoT responses');
eq(2, dotStats.dotMeasured, 'only measured DoT checks enter the denominator');

/* Test 4 rows: the four endings of a search must stay distinguishable — a name
   that passed, a filter that cuts by volume, an exhausted pool and a ban. */
const wlFound = sandbox.renderWlRow(0, 'Hetzner', 'Hetzner_HE-01', '91.98.156.82', 'found', 'ya.ru, vk.com');
truthy(wlFound.includes('status ok') && wlFound.includes('Найдено') && wlFound.includes('ya.ru, vk.com'), 'a found white name is rendered with the names themselves');

const wlVolume = sandbox.renderWlRow(1, 'OVH', 'OVH_OVH-01', '5.196.63.68', 'volume', '2');
truthy(wlVolume.includes('status warn') && wlVolume.includes('Объём') && !wlVolume.includes('Найдено'), 'a volume filter is not reported as a missing name');

const wlNone = sandbox.renderWlRow(2, 'Gcore', 'Gcore_1_GCR-01', '62.112.221.146', 'none', '28');
truthy(wlNone.includes('status bad') && wlNone.includes('28'), 'an exhausted pool keeps the number of names tried');

const wlBanned = sandbox.renderWlRow(3, 'Vultr', 'Vultr_VLT-01', '209.250.243.50', 'banned', '8');
truthy(wlBanned.includes('status warn') && wlBanned.includes('Бан'), 'a ban is a warn, not a block');

const wlClean = sandbox.renderWlRow(4, 'Cloudflare', '-', '-', 'clean', '6');
truthy(wlClean.includes('status ok') && !wlClean.includes('li-mono'), 'an unblocked operator renders without a target address');

vm.runInContext('wlSum = { total: 14, blocked: 2, ok: 1 }; renderWlSummary();', sandbox);
const wlSumEl = sandbox.$('test-wl-sum');
truthy(!wlSumEl.hidden && wlSumEl.innerHTML.includes('2') && wlSumEl.innerHTML.includes('14'), 'the summary carries the denominator, not just a count of rows');
vm.runInContext('wlSum = { total: 14, blocked: 0, ok: 0 }; renderWlSummary();', sandbox);
truthy(sandbox.$('test-wl-sum').innerHTML.includes('ни один'), 'nothing blocked is said in words, not as an empty list');

const benchRowRunning = sandbox.renderBenchRow(0, 'fake_tls_auto', null, null, null, null, true);
truthy(benchRowRunning.includes('status info') && benchRowRunning.includes('spinner'), 'Bench running row renders with spinner');

const benchRowOk = sandbox.renderBenchRow(1, 'fake_tls_auto', 30, 30, 45, '-', false);
truthy(benchRowOk.includes('status ok') && benchRowOk.includes('100%') && benchRowOk.includes('45 мс'), 'Bench 100% row renders with status ok and 100%');

const benchRowFail = sandbox.renderBenchRow(2, 'default', 0, 30, 0, 'tls_rst', false);
truthy(benchRowFail.includes('status bad') && benchRowFail.includes('0%') && benchRowFail.includes('TLS RST'), 'Bench failed row renders with status bad and reason');

const benchRowSvc = sandbox.renderBenchRow(3, 'fake_tls_auto', 20, 30, 40, '-', false, 1, 0);
truthy(benchRowSvc.includes('YT ✓') && benchRowSvc.includes('DC ✗'), 'Bench row displays YouTube and Discord status pills');

sandbox.renderBenchBest('fake_tls_auto', 25, 30, 45, 'alt4', 'fake_tls_auto');
const bestEl = sandbox.$('bench-best');
truthy(bestEl.innerHTML.includes('YouTube Focus') && bestEl.innerHTML.includes('alt4'), 'Bench best renders dedicated YouTube focus button when different');

// ── Wilson score strategy ranking ─────────────────────────────────────────
sect('Wilson score strategy ranking');
truthy(typeof sandbox.wilsonScore === 'function', 'wilsonScore helper is exported');
eq(0, sandbox.wilsonScore(0, 0), 'wilsonScore returns 0 on zero total');
const scoreLuckySingle = sandbox.wilsonScore(1, 1);
const scoreSolidBatch = sandbox.wilsonScore(29, 30);
truthy(scoreSolidBatch > scoreLuckySingle, 'Wilson score prioritizes high sample size (29/30) over 1/1 fluke');
truthy(scoreLuckySingle > 0.15 && scoreLuckySingle < 0.35, '1/1 Wilson score lower bound is discounted (~0.20)');
truthy(scoreSolidBatch > 0.75 && scoreSolidBatch < 0.95, '29/30 Wilson score lower bound is solid (~0.83)');

// ── 3. Strategy auto-selection logic ───────────────────────────────────────
sect('strategy auto-selection logic');

// 3.1: Clean run -> retains default or current
const recClean = sandbox.analyzeProbeResults(
  { 0: { host: 'google.com', list: [{ ok: true, ms: 20 }, { ok: true, ms: 22 }, { ok: true, ms: 21 }] } },
  { 0: { provider: 'Cloudflare', status: 'clean', detail: '32KB' } },
  { 0: { name: 'Google', udp: 'ok', doh: 'ok', subst: 'ok' } }
);
truthy(recClean.isClean === true, 'clean run sets isClean flag');
eq('default', recClean.strategy, 'clean run recommends default strategy');

// 3.2: TCP 16KB + SNI block -> recommends fake_tls_auto_alt2
const recTcpAlert = sandbox.analyzeProbeResults(
  { 0: { host: 'rutracker.org', list: [{ ok: false, reason: 'tls_alert' }] } },
  { 0: { provider: 'Hetzner', status: 'detected', detail: '16KB' } },
  { 0: { name: 'Cloudflare', udp: 'ok', doh: 'ok', subst: 'ok' } }
);
eq('fake_tls_auto_alt2', recTcpAlert.strategy, 'TCP16 + TLS Alert recommends fake_tls_auto_alt2');

// 3.3: Pure TCP 16KB -> recommends alt4_mod
const recTcpOnly = sandbox.analyzeProbeResults(
  { 0: { host: 'cdn.example.com', list: [{ ok: true, ms: 30 }] } },
  { 0: { provider: 'Hetzner', status: 'detected', detail: '16KB' } },
  {}
);
eq('alt4_mod', recTcpOnly.strategy, 'pure TCP16 filter recommends alt4_mod');

// 3.4: Pure SNI block (TLS Alert) -> recommends fake_tls_auto
const recSniOnly = sandbox.analyzeProbeResults(
  { 0: { host: 'discord.com', list: [{ ok: false, reason: 'tls_alert' }] } },
  {},
  {}
);
eq('fake_tls_auto', recSniOnly.strategy, 'pure TLS Alert recommends fake_tls_auto');

// 3.5: TLS RST active reset -> recommends fake_tls_auto
const recRst = sandbox.analyzeProbeResults(
  { 0: { host: 'youtube.com', list: [{ ok: false, reason: 'tls_rst' }] } },
  {},
  {}
);
eq('fake_tls_auto', recRst.strategy, 'TLS RST recommends fake_tls_auto');

// 3.6: Silent drop / timeout -> recommends alt11
const recDrop = sandbox.analyzeProbeResults(
  { 0: { host: 'medium.com', list: [{ ok: false, reason: 'drop' }] } },
  {},
  {}
);
eq('alt11', recDrop.strategy, 'silent drop recommends alt11');

// 3.7: DNS substitution warning
const recDnsHijack = sandbox.analyzeProbeResults(
  { 0: { host: 'clean.site', list: [{ ok: true, ms: 10 }] } },
  {},
  { 0: { name: 'ISP', udp: 'ok', doh: 'none', dot: 'none', subst: 'stub', detail: 'STUB (198.18.0.5)' } }
);
truthy(recDnsHijack.dnsWarning.length > 0, 'a substituted DNS answer emits dnsWarning');

const recDnsDot = sandbox.analyzeProbeResults(
  { 0: { host: 'clean.site', list: [{ ok: true, ms: 10 }] } },
  {},
  { 0: { name: 'Quad9', udp: 'ok', doh: 'ok', dot: 'fail', subst: 'ok', detail: 'OK' } }
);
truthy(recDnsDot.dnsWarning.length > 0, 'a filtered port 853 emits dnsWarning');

// 3.7b: the DNS tab diagnoses the resolver, never pushes a strategy
vm.runInContext("currentTestTab = 'dns'; dnsResults = { 0: { name: 'ISP', ip: '192.168.1.1', udp: 'ok', doh: 'ok', dot: 'fail', subst: 'stub', detail: 'STUB (198.18.0.5)' } };", sandbox);
vm.runInContext('renderRecommendation()', sandbox);
const dnsTabHtml = sandbox.$('test-recommendation').innerHTML;
truthy(dnsTabHtml.length > 0, 'the DNS tab still gets its own verdict');
truthy(dnsTabHtml.indexOf('Проверка DNS') >= 0, 'the DNS verdict is titled as a DNS check, not as autoselection');
truthy(dnsTabHtml.indexOf('startBenchFromRec') < 0, 'the DNS tab offers no full autoselection');
truthy(dnsTabHtml.indexOf('applyRecommendedStrategy') < 0, 'the DNS tab offers no strategy to apply');
// 3.7c: an unmeasured reference is stated, not hidden behind a clean verdict
vm.runInContext("currentTestTab = 'dns'; dnsResults = { 0: { name: 'ISP', ip: '192.168.1.1', udp: 'ok', doh: 'fail', dot: 'fail', subst: 'unknown', detail: 'OK' } }; dnsTruth = { measured: false, n: 0 };", sandbox);
vm.runInContext('renderRecommendation()', sandbox);
truthy(sandbox.$('test-recommendation').innerHTML.indexOf('Эталон не измерен') >= 0,
  'a DNS run without a measured reference says so in the verdict');
vm.runInContext('dnsTruth = { measured: true, n: 2 }; renderRecommendation()', sandbox);
truthy(sandbox.$('test-recommendation').innerHTML.indexOf('Эталон не измерен') < 0,
  'a measured reference carries no caveat');
// 3.7d: DoH-only row rendering (UDP: —, no (-)), DoH MITM warning, and no_ca note
const dohOnlyHtml = sandbox.renderDnsRow(9, 'LibreDNS', '-', 'none', 'ok', 'ok', 'ok', '-');
truthy(dohOnlyHtml.indexOf('UDP: —') >= 0 && dohOnlyHtml.indexOf('(-)') < 0 && dohOnlyHtml.indexOf('LibreDNS') >= 0,
  'DoH-only row renders UDP dash cleanly without (-) placeholder');
const dohMitmHtml = sandbox.renderDnsRow(10, 'MitmDoH', '1.1.1.1', 'ok', 'mitm', 'ok', 'ok', 'OK');
truthy(dohMitmHtml.indexOf('DoH: MITM') >= 0 && dohMitmHtml.indexOf('СБОЙ') >= 0,
  'DoH MITM flags row with failure state');
vm.runInContext("currentTestTab = 'dns'; dnsResults = { 0: { name: 'A', ip: '-', udp: 'none', doh: 'mitm', dot: 'no_ca', subst: 'ok', detail: '-' } }; dnsTruth = { measured: true, n: 2 }; renderRecommendation();", sandbox);
const dnsMitmHtml = sandbox.$('test-recommendation').innerHTML;
truthy(dnsMitmHtml.indexOf('Шифрованный DNS перехватывается') >= 0 && dnsMitmHtml.indexOf('без проверки CA (1)') >= 0,
  'DNS verdict surfaces DoH MITM interception and missing-CA note');
vm.runInContext("currentTestTab = 'all'; dnsResults = {}; dnsTruth = null; renderRecommendation()", sandbox);

// 3.7d: a run without curl says which measurements it could not make
sandbox.setHTML = (id, html) => { if(id === 'test-warn') sandbox.__warn = html; };
sandbox.__warn = '';
vm.runInContext("probeTool = 'wget'; renderTestWarn()", sandbox);
truthy(sandbox.__warn.indexOf('curl не найден') >= 0,
  'a wget-only run explains which probes need curl');
truthy(sandbox.__warn.includes('Для DoT используется системный TLS-клиент'), 'DoT remains available without curl');
vm.runInContext("probeTool = 'curl'; renderTestWarn()", sandbox);
truthy(sandbox.__warn.indexOf('curl не найден') < 0, 'a curl run carries no such caveat');

// 3.8: Tab selection
sandbox.selectTestTab('ru');
eq('ru', vm.runInContext('currentTestTab', sandbox), 'selectTestTab switches to ru tab');
truthy(!vm.runInContext("TEST_TABS.some(t => t[0] === 'domain')", sandbox), 'TEST_TABS no longer contains moved domain tab');
sandbox.selectBenchTab('domain');
eq('domain', vm.runInContext('currentBenchTab', sandbox), 'selectBenchTab switches to domain subtab');
sandbox.selectBenchTab('reachability');
eq('reachability', vm.runInContext('currentBenchTab', sandbox), 'selectBenchTab switches to reachability subtab');
sandbox.selectBenchTab('strategies');
eq('strategies', vm.runInContext('currentBenchTab', sandbox), 'selectBenchTab switches back to strategies subtab');

// ── net-info ──────────────────────────────────────────────────────────────
sect('net-info parsing');
const net = vm.runInContext(`parseNetInfo('NET\\t5.18.158.84\\tRU\\tZ-Telecom\\tAS41733 Z-Telecom\\twlan0\\t192.168.1.1\\t8.8.8.8,1.1.1.1\\trunning\\talt13\\n')`, sandbox);
eq('5.18.158.84', net.ip, 'the IP is read from the NET line');
eq('Z-Telecom', net.isp, 'the provider is read');
eq('8.8.8.8,1.1.1.1', net.dns, 'DNS servers are read');
eq('running', net.status, 'the service state is read');
eq('alt13', net.strategy, 'the strategy is read');
const netEmpty = vm.runInContext(`parseNetInfo('NET\\t—\\t—\\t—\\t—\\twlan0\\t—\\t—\\tstopped\\t—')`, sandbox);
eq(undefined, netEmpty.ip, 'a dash means no value');
eq('stopped', netEmpty.status, 'known fields survive next to dashes');
eq(0, Object.keys(vm.runInContext(`parseNetInfo('')`, sandbox)).length, 'an empty answer gives an empty object');
// The line comes from cmd_net_info in nfqws2-ctl: one %s per NET_FIELDS entry.
const ctlDir = path.join(REPO, 'lib', 'ctl');
const ctlSrc = [
  fs.readFileSync(path.join(REPO, 'bin', 'nfqws2-ctl'), 'utf8'),
  ...fs.readdirSync(ctlDir).filter(f => f.endsWith('.sh')).sort()
    .map(f => fs.readFileSync(path.join(ctlDir, f), 'utf8')),
].join('\n');
const fmt = /printf 'NET((?:\\t%s)+)\\n'/.exec(ctlSrc);
truthy(!!fmt, 'nfqws2-ctl prints the NET line');
eq(vm.runInContext('NET_FIELDS.length', sandbox), fmt ? fmt[1].split('%s').length - 1 : -1,
  'the WebUI reads as many fields as nfqws2-ctl prints');

// ── 4. Report generation ───────────────────────────────────────────────────
sect('report formatting');
vm.runInContext(`
netInfoData = {
  ip: '5.18.158.84',
  loc: 'RU',
  isp: 'Z-Telecom',
  asn: 'AS41733',
  status: 'running',
  strategy: 'fake_tls_auto',
  dns: '8.8.8.8'
};
currentTestTab = 'all';
webResults = {
  0: { host: 'youtube.com', list: [{ ok: true, ms: 30 }, { ok: true, ms: 32 }] }
};
tcp16Results = {
  0: { provider: 'Hetzner', ip: '91.98.156.82', status: 'detected', detail: '16KB' }
};
dnsResults = {
  0: { name: 'Cloudflare', ip: '1.1.1.1', udp: 'ok', doh: 'ok', dot: 'ok', subst: 'ok', detail: 'OK' },
  1: { name: 'ISP DNS', ip: '192.168.1.1', udp: 'ok', doh: 'none', dot: 'none', subst: 'stub', detail: 'STUB (198.18.0.5)' }
};
benchResults = {
  default: { idx: 0, name: 'default', ok: 5, total: 30, avg_ms: 120, top_fail: 'tls_rst' },
  fake_tls_auto: { idx: 1, name: 'fake_tls_auto', ok: 30, total: 30, avg_ms: 42, top_fail: '-' }
};
benchBestStrat = { name: 'fake_tls_auto', ok: 30, total: 30, avg_ms: 42 };
`, sandbox);

let copiedText = '';
sandbox.navigator.clipboard = {
  writeText: txt => { copiedText = txt; }
};
sandbox.copyTestReport();

truthy(copiedText.includes('### DPI Detector (nfqws2-android)'), 'report header is present');
truthy(copiedText.includes('5.18.158.84') && copiedText.includes('Z-Telecom'), 'network info is present in report');
truthy(copiedText.includes('youtube.com'), 'web test is present in report');
truthy(copiedText.includes('Блок @ 16KB'), 'TCP16 test is present in report');
truthy(copiedText.includes('Ответ DNS на порту 853 не проверен'), 'report does not promote legacy TLS results to DoT');
truthy(copiedText.includes('STUB (198.18.0.5)'), 'the report names the substitution kind');
truthy(!copiedText.includes('#### Telegram'), 'empty Telegram group stays hidden');
truthy(copiedText.includes('Рекомендованная стратегия'), 'strategy recommendation is present in report');

sect('partial diagnostics and report consistency');
for(const [name, web, tcp] of [
  ['empty host', {0:{list:[]}}, {}],
  ['skipped', {0:{list:[{skip:true}]}}, {}],
  ['truncated', {0:{list:[{ok:true}], expected:4}}, {}],
  ['mixed TLS', {0:{list:[{ok:true},{reason:'timeout'}]}}, {}],
  ['no TCP16 measurement', {}, {0:{status:'inconclusive'}}],
  ['invalid TCP16 session', {}, {0:{status:'early'}}]
]){
  const rec = sandbox.analyzeProbeResults(web, tcp, {});
  truthy(rec.inconclusive && !rec.isClean && !rec.strategy, name + ' cannot establish a clean run or suggest a strategy');
}
const diagEl = sandbox.$('test-recommendation');
vm.runInContext(`
  webResults[0].list.push({skip:true});
  tgResults = {0:{name:'DC2', ip:'192.0.2.2', status:'ok', detail:'35'},1:{name:'DC4',ip:'192.0.2.4',status:'fail'}};
  tgMedia = {status:'ok',speed:'1.2 MB/s'};
  tgAffinity = {name:'DC2', latency:'35ms'};
  selectTestTab('tg');
`, sandbox);
truthy(diagEl.innerHTML.includes('1 из 2') && !diagEl.innerHTML.includes('стратегии'), 'Telegram tab only reports measured TCP and media results');
sandbox.copyTestReport();
truthy(copiedText.includes('youtube.com: 2/2') && copiedText.includes('Пропущено 1'), 'web denominator excludes skipped attempts in report');
truthy(copiedText.includes('DC2 (35ms)') && copiedText.includes('1.2 MB/s') && copiedText.includes('DC4 (192.0.2.4)') && !copiedText.includes('Рекомендованная стратегия'), 'Telegram report retains all DCs, affinity and speed without stale strategy');
vm.runInContext("selectTestTab('web')", sandbox);
truthy(!diagEl.innerHTML.includes('Обнаружен фильтр TCP'), 'web result excludes the TCP16 tab');
vm.runInContext("tcp16Results[0].status = 'inconclusive'; selectTestTab('tcp16')", sandbox);
truthy(diagEl.innerHTML.includes('Недостаточно данных') && !diagEl.innerHTML.includes('startBenchFromRec'), 'an uncertain TCP16 result offers no automatic selection');
vm.runInContext(`
  dnsTruth = {measured:false, partial:true};
  dnsResults = {0:{name:'ISP',ip:'192.0.2.1',udp:'ok',doh:'ok',dot:'tls',subst:'timeout',detail:'TIMEOUT (2/3)',counts:{compared:1,matched:1,timeouts:2,unknown:0}}};
  selectTestTab('dns');
`, sandbox);
truthy(diagEl.innerHTML.includes('Проверка DNS неполная') && diagEl.innerHTML.includes('части имён'), 'partial reference and timeouts cannot yield a clean verdict');
sandbox.copyTestReport();
truthy(copiedText.includes('Только TLS на порту 853') && copiedText.includes('Совпадения 1/1, тайм-ауты 2') && !copiedText.includes('DoT=ok') && !copiedText.includes('Подмена=TIMEOUT'), 'report separates the TLS handshake from DNS and retains counts');
sandbox.dotAnswers = dotAnswers;
vm.runInContext(`
  dnsTruth = null;
  dnsResults = {0:{name:'Example',ip:'-',udp:'none',doh:'none',dot:'answered',subst:'unknown',replies:dotAnswers}};
  renderRecommendation();
`, sandbox);
truthy(diagEl.innerHTML.includes('Ответы DoT получены') && diagEl.innerHTML.includes('1 из 1'), 'a DoT-only check reports its own results');
sandbox.copyTestReport();
truthy(copiedText.includes('DoT rutor.info — 192.0.2.2, 192.0.2.3') && !copiedText.includes('не проверен'), 'report exports verified DNS answers');
vm.runInContext("dnsResults[0].dot = 'skip'; renderRecommendation()", sandbox);
truthy(diagEl.innerHTML.includes('Нет результата DoT') && !diagEl.innerHTML.includes('Ответы DNS совпадают'), 'missing DoT helper is visible');
eq(1, sandbox.dnsStats([{doh:'cert',dot:'cert'}]).cert, 'certificate failures on two transports count one server');
eq(0, sandbox.dnsStats([{udp:'skip',subst:'unknown'},{udp:'none',subst:'ok'}]).compared, 'only UDP comparisons enter the denominator');
vm.runInContext("testIncomplete = true; selectTestTab('web')", sandbox);
sandbox.copyTestReport();
truthy(copiedText.includes('Проверка не завершена') && !copiedText.includes('Рекомендованная стратегия'), 'incomplete run suppresses stale recommendations in export');
vm.runInContext(`
  testIncomplete = false;
  selectTestTab('web');
  tlsDiffResult = {host:{verdict:'tls13_failed'}};
  quicStatusResult = {host:{verdict:'failed'}};
  renderQuicIndicator();
`, sandbox);
const failureText = sandbox.$('test-quic-status').innerHTML;
sandbox.selectTestTab('tg');
truthy(sandbox.$('test-quic-status').hidden, 'Telegram tab hides unrelated QUIC and TLS measurements');
truthy(failureText.includes('Не удалось установить TLS 1.3') && failureText.includes('QUIC недоступен') && !failureText.includes('ТСПУ'), 'transport failure alone leaves cause unknown');
vm.runInContext("tgResults={}; tgMedia=null; tgAffinity=null; dnsTruth=null; selectTestTab('all')", sandbox);

let copiedBench = '';
sandbox.navigator.clipboard = {
  writeText: async txt => { copiedBench = txt; }
};
sandbox.copyBenchReport();
truthy(copiedBench.includes('Автоподбор стратегий'), 'bench header is present in bench report');
truthy(copiedBench.includes('fake_tls_auto (fake_tls_auto) — 30/30, 42 мс'), 'winning strategy is reported in bench report');

// ── 5. QUIC & CDN indicators ──────────────────────────────────────────────
sect('QUIC & CDN indicator rendering');

vm.runInContext(`
quicStatusResult = {
  'youtube.com': { verdict: 'blocked', desc: 'QUIC (HTTP/3) глушится провайдером' }
};
tlsDiffResult = {
  'youtube.com': { verdict: 'tls13_blocked', desc: 'TLS 1.3 заблокирован ТСПУ, TLS 1.2 доступен' }
};
discoveredGoogleVideoCdn = 'rr1---sn-h0jelne7.googlevideo.com';
var quicElHtml = '';
var quicElHidden = true;
$ = id => {
  if (id === 'test-quic-status') {
    return {
      set innerHTML(h) { quicElHtml = h; },
      get innerHTML() { return quicElHtml; },
      set hidden(val) { quicElHidden = val; },
      get hidden() { return quicElHidden; }
    };
  }
  return { textContent: '', innerHTML: '', hidden: false, disabled: false, insertAdjacentHTML: () => {} };
};
renderQuicIndicator();
`, sandbox);

const qHtml = sandbox.quicElHtml;
truthy(!sandbox.quicElHidden, 'QUIC indicator is visible when results exist');
truthy(qHtml.includes('QUIC глушится ТСПУ'), 'QUIC badge shows blocked status');
truthy(qHtml.includes('rr1---sn-h0jelne7.googlevideo.com'), 'discovered GoogleVideo CDN is rendered');
truthy(qHtml.includes('TLS 1.3 заблокирован'), 'TLS diff summary is rendered');

copiedText = '';
sandbox.navigator.clipboard.writeText = txt => { copiedText = txt; };
sandbox.copyTestReport();
truthy(copiedText.includes('QUIC и региональные CDN'), 'QUIC & CDN section present in test report');
truthy(copiedText.includes('rr1---sn-h0jelne7.googlevideo.com'), 'GoogleVideo CDN present in test report');

// ── 6. Strategy bench selector ─────────────────────────────────────────────
sect('strategy bench selector');
const benchCalls = [];
vm.runInContext(`
  var _storeMap = new Map();
  store = {
    get: k => (_storeMap.has(k) ? _storeMap.get(k) : null),
    set: (k, v) => _storeMap.set(k, String(v)),
    del: k => _storeMap.delete(k)
  };
  _els = {};
  $ = id => (_els[id] = _els[id] || {
    textContent: '', innerHTML: '', hidden: false, disabled: false, dataset: {},
    attrs: {},
    setAttribute: function(k, v){ this.attrs[k] = String(v); },
    querySelectorAll: () => [],
    querySelector: () => null,
    classList: { toggle: () => {}, add: () => {}, remove: () => {} },
    insertAdjacentHTML: () => {}
  });
  strategies = [
    { name: 'default', kind: 'builtin', mod: false },
    { name: 'alt', kind: 'builtin', mod: false },
    { name: 'exp', kind: 'builtin', mod: false }
  ];
  currentStrategy = 'alt';
`, sandbox);
const benchToasts = [];
sandbox.toast = m => benchToasts.push(m);
sandbox.ctlx = async (args, ms, onLine, opts) => {
  benchCalls.push({ args, ms, opts });
  if (args[0] === 'bench-strategies' && typeof onLine === 'function') {
    onLine('BENCH_START\t2');
    onLine('BENCH_WARN\twhitelist');
    onLine('BENCH_WARN\twave');
    onLine('BENCH_WARN\twave');
    onLine('BENCH_RUN\t0\talt\t2');
    onLine('BENCH_RES\t0\talt\t1\t2\t50\t-');
    onLine('BENCH_REGRESSION\t0\talt\t1');
    onLine('BENCH_VERIFY\t0\talt');
    onLine('BENCH_RES\t0\talt\t2\t2\t50\t-');
    onLine('BENCH_GW_WARN\t0\talt\tgateway_unprimed');
    onLine('BENCH_QUIC\texample.org\tok');
    onLine('BENCH_BEST\talt\t2\t2\t50\t-\t-');
  }
  return { code: 0, out: '' };
};

// Selecting subset narrows runBench() CLI call and persists to store
sandbox.saveBenchSelection(['alt', 'exp', 'nonexistent']);
const effSub = sandbox.getEffectiveBenchStrategies();
eq('alt,exp', Array.isArray(effSub) ? effSub.join(',') : '', 'getEffectiveBenchStrategies filters deleted names and returns subset');
sandbox.renderBenchSelectSummary();
eq('Выбрано 2: alt, exp', sandbox.$('bench-select-summary').textContent, 'summary lists <= 3 chosen strategy names');

(async () => {
  await vm.runInContext('runBench()', sandbox);
  const subCall = benchCalls.find(c => c.args[0] === 'bench-strategies');
  truthy(!!subCall && subCall.args[1] === '--fast' && subCall.args[2] === '--strategies=alt,exp',
    'runBench sends --fast and --strategies=<csv> by default');
  truthy(subCall && subCall.opts && subCall.opts.idleMs > 0 && subCall.opts.maxMs >= 1800000,
    'runBench passes idle-activity watchdog timeout rather than a 10-minute cliff');
  eq(0, vm.runInContext('benchResults.alt.broken', sandbox), 'clean verify clears previous regression');
  truthy(vm.runInContext('benchResults.alt.gatewayWarning && benchBestStrat.quic.host === "example.org"', sandbox), 'benchmark report retains gateway warning and winner QUIC result');
  const bwEl = sandbox.$('bench-warn');
  const bwHtml = bwEl.innerHTML || '';
  eq(false, bwEl.hidden, 'BENCH_WARN reveals bench-warn banner container');
  truthy(bwHtml.includes('белым списком') && bwHtml.includes('волна блокировок'), 'BENCH_WARN renders whitelist and wave messages');
  eq(1, (bwHtml.match(/волна блокировок/g) || []).length, 'duplicate BENCH_WARN warnings are deduplicated');
  sandbox.resetBenchResults();
  eq(true, sandbox.$('bench-warn').hidden && sandbox.$('bench-warn').innerHTML === '', 'resetBenchResults clears and hides bench-warn');

  // Selecting all normalizes to null and omits filter arg; toggling fast mode off sends --full
  sandbox.saveBenchSelection(['default', 'alt', 'exp']);
  eq(null, sandbox.getEffectiveBenchStrategies(), 'all selected normalizes to null');
  sandbox.renderBenchSelectSummary();
  eq('Все доступные (3)', sandbox.$('bench-select-summary').textContent, 'summary displays total when all selected');

  benchCalls.length = 0;
  sandbox.setBenchFast(false);
  await vm.runInContext('runBench()', sandbox);
  const allCall = benchCalls.find(c => c.args[0] === 'bench-strategies');
  truthy(!!allCall && allCall.args.length === 2 && allCall.args[1] === '--full',
    'runBench sends plain --full without --strategies when all selected and fast mode is off');
  sandbox.setBenchFast(true);

  // Timeout handling: clears spinner state, shows toast, and fires probe-cancel
  benchCalls.length = 0;
  benchToasts.length = 0;
  sandbox.ctlx = async args => {
    benchCalls.push({ args });
    if (args[0] === 'bench-strategies') return { code: -1, out: '', err: 'Таймаут' };
    return { code: 0, out: 'OK' };
  };
  await vm.runInContext('runBench()', sandbox);
  eq(false, vm.runInContext('benchRunning', sandbox), 'benchRunning resets to false on timeout');
  eq('Превышено время ожидания', sandbox.$('bench-badge').textContent, 'badge displays timeout state rather than freezing silently');
  truthy(benchCalls.some(c => c.args[0] === 'probe-cancel'), 'timeout triggers probe-cancel cleanup');
  truthy(benchToasts.includes('Тестирование прервано по таймауту'), 'timeout notifies user via toast');

  // Restore clean ctlx mock for remaining checks
  sandbox.ctlx = async () => ({ code: 0, out: '' });

  // Quick selection helpers: Clear all disables Apply; Current selects active strategy
  vm.runInContext('pendingBenchSet = new Set(["default", "alt"]); benchSelectAll(false);', sandbox);
  eq(true, sandbox.$('bench-select-apply').disabled, 'apply button disables when 0 strategies checked');
  vm.runInContext('benchSelectCurrent();', sandbox);
  eq('alt', [...vm.runInContext('pendingBenchSet', sandbox)].join(','), 'benchSelectCurrent picks only active strategy');
  eq(false, sandbox.$('bench-select-apply').disabled, 'apply button enables when >= 1 checked');

  // Startup race safety: placeholder strategies (len=1) must not wipe persisted subset
  sandbox.store.set('nfq_bench_strats', JSON.stringify(['alt', 'exp']));
  sandbox.loadBenchSelection();
  vm.runInContext("strategies = [{ name: 'default', kind: 'builtin', mod: false }];", sandbox);
  eq('alt,exp', (sandbox.getEffectiveBenchStrategies() || []).join(','), 'startup placeholder keeps saved subset intact');

  // ── 7. TSPU diagnostics: IP-drop, GGC ISP cache, stability parser ──────
  sect('TSPU diagnostics (IP-drop, GGC origin, stability parser)');

  const recIpDrop = sandbox.analyzeProbeResults(
    { 0: { host: 'instagram.com', list: [{ ok: false, reason: 'drop' }, { ok: false, reason: 'drop' }] } },
    {},
    {},
    { 'instagram.com': { verdict: 'ip_drop', desc: 'ip_drop' } }
  );
  truthy(recIpDrop && recIpDrop.ipDrop === true && recIpDrop.strategy === '', 'IP-drop avoids recommending packet desync strategy');
  truthy(recIpDrop.title.includes('IP-блокировка'), 'IP-drop verdict title clearly states IP block');

  const recSniDisc = sandbox.analyzeProbeResults(
    { 0: { host: 'discord.com', list: [{ ok: false, reason: 'drop' }] } },
    {},
    {},
    { 'discord.com': { verdict: 'sni_filter', desc: 'sni_filter' } }
  );
  eq('alt11', recSniDisc.strategy, 'confirmed SNI-filter preserves alt11 bypass recommendation');

  let quicBoxHtml = '';
  sandbox.$ = id => id === 'test-quic-status'
    ? { get innerHTML() { return quicBoxHtml; }, set innerHTML(h) { quicBoxHtml = h; }, hidden: false }
    : (_elsCache[id] = _elsCache[id] || { textContent: '', innerHTML: '', hidden: false, disabled: false, dataset: {}, attrs: {}, setAttribute: function(k, v){ this.attrs[k] = String(v); }, querySelectorAll: () => [], querySelector: () => null, classList: { toggle: () => {}, add: () => {}, remove: () => {} }, insertAdjacentHTML: () => {} });
  var _elsCache = {};
  vm.runInContext("discoveredGoogleVideoCdn = 'rr5---sn-cache.googlevideo.com'; discoveredGoogleVideoOrigin = { ip: '93.184.216.34', kind: 'isp_cache' }; renderQuicIndicator();", sandbox);
  truthy(quicBoxHtml.includes('Кэш провайдера GGC (93.184.216.34)'), 'renderQuicIndicator flags ISP GGC cache IP');

  copiedText = '';
  sandbox.copyTestReport();
  truthy(copiedText.includes('(isp_cache · 93.184.216.34)'), 'copyTestReport includes GGC origin classification');

  vm.runInContext("dcStabState = { domain: 'youtube.com', duration: 30, svc: 'running', ticks: 0, ok: 0, fail: 0, firstFail: 0, windows: [], verdict: '', done: false, stopped: false };", sandbox);
  ['STAB_START\tyoutube.com\t30\trunning',
   'STAB_TICK\t1\tok\t204\t0\t18',
   'STAB_TICK\t13\tfail\t000\t0\t4000',
   'STAB_WIN\t1-10\t10\t0',
   'STAB_WIN\t11-20\t2\t8',
   'STAB_WIN\t21-30\t0\t10',
   'STAB_DONE\tadaptive\t12\t18\t13'
  ].forEach(line => sandbox.parseStabilityLine(vm.runInContext('dcStabState', sandbox), line));
  const stabObj = vm.runInContext('dcStabState', sandbox);
  eq('adaptive', stabObj.verdict, 'parseStabilityLine records adaptive verdict');
  eq(13, stabObj.firstFail, 'parseStabilityLine tracks first failure second');
  eq(3, stabObj.windows.length, 'parseStabilityLine accumulates 10s windows');
  vm.runInContext('$ = id => (_els[id] = _els[id] || { textContent: "", innerHTML: "", hidden: false, disabled: false, dataset: {}, attrs: {}, setAttribute: function(){}, querySelectorAll: () => [], querySelector: () => null, classList: { toggle: () => {}, add: () => {}, remove: () => {} }, insertAdjacentHTML: () => {} }); dcRenderStability();', sandbox);
  const stabHtml = vm.runInContext('(_els["dc-stab-box"] || {}).innerHTML || ""', sandbox);
  truthy(stabHtml.includes('Адаптивный ТСПУ') && stabHtml.includes('dcOpenAdaptiveBench'), 'dcRenderStability renders adaptive warning and bench shortcut');

  const navTargets = [];
  sandbox.navigate = p => navTargets.push(p);
  sandbox.startBenchFromRec();
  sandbox.dcOpenAdaptiveBench();
  eq('bench,bench', navTargets.join(','), 'startBenchFromRec and dcOpenAdaptiveBench both navigate to bench tab');

  truthy(probeReason && probeReason.http_451, 'PROBE_REASON exposes http_451 classification');
  truthy(probeReason && probeReason.bad_body, 'PROBE_REASON exposes bad_body classification');

  vm.runInContext("discoveredGoogleVideoCdn = 'rr5---sn-cache.googlevideo.com'; discoveredGoogleVideoDelivery = 'degraded'; renderQuicIndicator();", sandbox);
  truthy((sandbox.$('test-quic-status').innerHTML || '').includes('degraded'), 'renderQuicIndicator surfaces degraded YouTube video delivery');
  copiedText = '';
  sandbox.copyTestReport();
  truthy(copiedText.includes('YouTube Video Delivery: degraded'), 'copyTestReport records YouTube Video Delivery state');

  vm.runInContext("quicStatusResult = { 'www.youtube.com': { verdict: 'blocked', desc: 'blocked' } }; discoveredGoogleVideoCdn = 'rr1---sn-sabr.googlevideo.com'; discoveredGoogleVideoDelivery = 'sabr_quic'; discoveredGoogleVideoPool = { tlsSummary: '4/4', httpSummary: '4/4', rows: [] }; renderQuicIndicator();", sandbox);
  const sabrHtml = sandbox.$('test-quic-status').innerHTML || '';
  truthy(sabrHtml.includes('YouTube SABR переведён на QUIC'), 'renderQuicIndicator shows SABR QUIC delivery status');
  truthy(sabrHtml.includes('TLS 4/4') && sabrHtml.includes('HTTP/80 4/4'), 'renderQuicIndicator renders GGC pool summary');
  truthy(!sabrHtml.includes('Блокировать QUIC'), 'renderQuicIndicator avoids advising Block QUIC when YouTube SABR relies on QUIC');

  vm.runInContext("discoveredGoogleVideoDelivery = 'sni_blackhole'; renderQuicIndicator();", sandbox);
  truthy((sandbox.$('test-quic-status').innerHTML || '').includes('GGC TLS-CH blackhole'), 'renderQuicIndicator flags GGC TLS-CH blackhole route class');

  const quirkRecOk = sandbox.analyzeProbeResults({
    0: { host: 'www.youtube.com', list: [{ ok: false, proto: 2, reason: 'tls_rst' }, { ok: false, proto: 3, reason: 'drop' }, { ok: true, proto: 4, ms: 42 }] }
  }, {}, {});
  truthy(quirkRecOk && quirkRecOk.stats && quirkRecOk.stats.okWeb === 1, 'analyzeProbeResults treats QUIC-quirk host with passing proto=4 as working');

  const quirkRecHttpOnly = sandbox.analyzeProbeResults({
    0: { host: 'www.youtube.com', list: [{ ok: true, proto: 1, ms: 20 }, { ok: false, proto: 2, reason: 'tls_rst' }, { ok: false, proto: 3, reason: 'drop' }, { ok: false, proto: 4, reason: 'drop' }] }
  }, {}, {});
  truthy(quirkRecHttpOnly && quirkRecHttpOnly.stats && quirkRecHttpOnly.stats.okWeb === 0, 'analyzeProbeResults does NOT treat HTTP/80-only without QUIC as working YouTube');

  const fakeIpHtml = sandbox.dcRender('blocked.example', { mode: 'list', lists: [], ip: '198.18.0.5', fakeIp: '198.18.0.5', realIp: '93.184.216.34', disc: '', tries: [], keep: '' }, true);
  truthy(fakeIpHtml.includes('Fake-IP DNS') && fakeIpHtml.includes('198.18.0.5'), 'dcRender highlights Fake-IP VPN DNS interception');

  truthy(probeReason && probeReason.mtls_required, 'PROBE_REASON exposes mtls_required classification');
  const mtlsRec = sandbox.analyzeProbeResults({
    0: { host: 'push.example', list: [{ ok: false, proto: 2, reason: 'mtls_required' }, { ok: false, proto: 3, reason: 'mtls_required' }] }
  }, {}, {});
  truthy(mtlsRec && mtlsRec.stats && mtlsRec.stats.okWeb === 1, 'analyzeProbeResults treats mTLS-only hosts as reachable rather than DPI blocked');

  const spaAssetHtml = sandbox.dcRender('spa.example', { mode: 'list', lists: [], ip: '93.184.216.34', fakeIp: '', realIp: '', dnsPoison: '', disc: '', asset: { status: 'freeze', path: '/assets/app.js', bytes: 15360 }, tries: [{ ok: true, v: '20' }], keep: 'ok' }, true);
  truthy(spaAssetHtml.includes('SPA-ассет обрывается (15 КБ)') && spaAssetHtml.includes('/assets/app.js'), 'dcRender surfaces same-origin SPA asset cutoff');

  const dnsPoisonHtml = sandbox.dcRender('poison.example', { mode: 'list', lists: [], ip: '', fakeIp: '', realIp: '93.184.216.34', dnsPoison: '93.184.216.34', disc: '', asset: null, tries: [{ ok: false, v: 'dns_fail' }], keep: '' }, true);
  truthy(dnsPoisonHtml.includes('Блокировка DNS (NXDOMAIN/отказ)') && dnsPoisonHtml.includes('93.184.216.34'), 'dcRender surfaces NXDOMAIN DNS_POISON alongside DoH IP');

  // DNS verdict priority: DoH/DoT TLS MITM must outrank UDP/DoH unavailability warning
  vm.runInContext("dnsTruth = { measured: true }; dnsResults = { 0: { udp: 'ok', doh: 'fail', dot: 'ok', subst: 'ok' }, 1: { udp: 'fail', doh: 'mitm', dot: 'ok', subst: 'ok' } }; renderDnsVerdict($('dns-verdict'));", sandbox);
  const mitmVerdictHtml = vm.runInContext("($('dns-verdict') || {}).innerHTML || ''", sandbox);
  truthy(mitmVerdictHtml.includes('Шифрованный DNS перехватывается') && mitmVerdictHtml.includes('helper err'), 'renderDnsVerdict does not let udp/doh fail warning mask DoH/DoT TLS MITM');

  vm.runInContext("dnsResults = { 0: { udp: 'fail', doh: 'ok', dot: 'mitm', subst: 'ok' } }; renderDnsVerdict($('dns-verdict'));", sandbox);
  const dotMitmVerdictHtml = vm.runInContext("($('dns-verdict') || {}).innerHTML || ''", sandbox);
  truthy(dotMitmVerdictHtml.includes('DoT перехватывается') && dotMitmVerdictHtml.includes('helper err'), 'renderDnsVerdict surfaces DoT TLS MITM alongside UDP fail');

  finish();
})().catch(e => {
  console.error(e);
  process.exit(1);
});
