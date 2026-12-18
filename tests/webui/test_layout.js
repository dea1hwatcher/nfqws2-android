#!/usr/bin/env node
/*
 * Browser tests for webroot/index.html: rendered geometry, plus the handful of
 * interactions whose cost or correctness only shows up in a real page (the
 * package search, which must not shell out per keystroke).
 *
 * The page is a KernelSU WebUI: it renders its lists from `ksu.exec` output, so
 * opening the file in a browser shows an empty skeleton and every visual
 * conclusion drawn from it is wrong. This test stubs the bridge, renders the
 * page in headless Chromium at real device widths and asserts the geometry —
 * which is how the layout regressions fixed on 2026-10-04 were found, and what
 * keeps them from coming back.
 *
 * Needs playwright + a chromium build; exits 0 with SKIP when absent.
 */
'use strict';

const path = require('path');

let chromium;
try {
  ({ chromium } = require('playwright'));
} catch (e) {
  process.stdout.write('SKIP  playwright is not installed (set NODE_PATH to a workspace that has it)\n');
  process.exit(0);
}

const REPO = path.resolve(__dirname, '..', '..');
const INDEX = 'file:///' + path.join(REPO, 'webroot', 'index.html').replace(/\\/g, '/');

// import_safe_name() strips quotes, but a file dropped straight into imports/
// (by an older version, a backup, a root shell) never went through it.
const HOSTILE_IMPORT = "x');window.__pwned=1;//";

const STATUS = JSON.stringify({
  running: true, pid: '4710', uptime: 52, strategy: 'alt13', version: 'v1.3.6', mode: 'auto',
  limiter: 'connmark_out', pkt_limit_out: 2, pkt_limit_in: 2, block_quic: 0, app_mode: 'off',
  autostart: 1, watchdog: 1, wakelock_on: 0, ipv6: 1, vpn_pause: 1,
  log_level: 0, qdrop: 0, queue: 300,
  app_uids: 1, stealth: { mode: 'none', detail: '' },
  counts: { user: 381, auto: 25, exclude: 2839, ipset: 28420, ipset_exclude: 637, apps: 1 },
});
const STRATEGIES = 'default\nalt\nalt2\nalt3\nalt13\nfake_tls_auto\nsimple_fake\nhardcorp74\nkrushaaa\nMartinBacker\nUvvi2\neduncey\nexp';

const STUB = `
window.__calls = [];
window.ksu = { exec: function(cmd, opts, cb){
  var args = [opts, cb], id = null;
  for (var i = args.length - 1; i >= 0; i--) {
    if (typeof args[i] === 'string') { id = args[i]; break; }
  }
  window.__calls.push(cmd);
  var out = 'OK';
  if (cmd.indexOf('json-status') >= 0) out = ${JSON.stringify(STATUS)};
  else if (cmd.indexOf('list-strategies') >= 0) out = ${JSON.stringify(STRATEGIES)};
  else if (cmd.indexOf('get-strategy') >= 0) out = 'alt13';
  else if (cmd.indexOf('get-list') >= 0 && cmd.indexOf('apps') >= 0) out = 'com.termux\\ncom.example.one';
  else if (cmd.indexOf('get-list') >= 0) out = 'example.com';
  else if (cmd.indexOf('list-apps') >= 0) out = 'com.termux\\ncom.example.one\\ncom.example.two\\ncom.other';
  else if (cmd.indexOf('smart-status') >= 0) out = '{"active":1,"view":"wifi-1","offline":0,"learn":1,"nets":[{"id":"wifi-1","label":"Home","sites":0,"ok":0,"err":0,"current":1}],"variants":{},"problems":[]}';
  else if (cmd.indexOf('list-imports') >= 0) out = ${JSON.stringify(HOSTILE_IMPORT)};
  else if (cmd.indexOf('get-conf') >= 0) out = 'A=1';
  setTimeout(function(){ if (window[id]) window[id](0, out, ''); }, 0);
  return 'job';
}};
`;

const { sect, ok, fail, eq, truthy, finish } = require('./lib/assert');
const { dispatchSwipe } = require('./lib/gestures');

const VIEWPORTS = [
  { w: 360, dpr: 2.75, label: '360px' },
  { w: 400, dpr: 2.7, label: '400px' },
  { w: 467, dpr: 2.31, label: '467px (owner device)' },
];

(async () => {
  const browser = await chromium.launch();

  for (const vp of VIEWPORTS) {
    for (const mode of ['dark', 'light']) {
      const ctx = await browser.newContext({
        viewport: { width: vp.w, height: 900 },
        deviceScaleFactor: vp.dpr, isMobile: true, hasTouch: true,
      });
      await ctx.addInitScript(`try{localStorage.setItem('m3_mode','${mode}');}catch(e){}`);
      await ctx.addInitScript(STUB);
      const page = await ctx.newPage();
      const pageErrors = [];
      page.on('pageerror', e => pageErrors.push(e.message));
      await page.goto(INDEX, { waitUntil: 'load' });
      await page.waitForTimeout(700);
      // #mode and the other list-driven controls are built by renderMode() / PAGE_META
      await page.evaluate(() => {
        if (typeof devMode !== 'undefined') devMode = true;
        if (typeof renderParams === 'function' && typeof S !== 'undefined') renderParams(S);
        if (typeof renderMode === 'function') renderMode();
      });
      await page.waitForTimeout(300);

      const label = `${vp.label} ${mode}`;
      sect(label);

      eq('', pageErrors.join(' | '), 'the page loads without script errors');

      const geo = await page.evaluate(() => {
        // Every probe below is null-tolerant on purpose. This suite measures a
        // specific markup, and when that markup changes the old behaviour was to
        // throw inside page.evaluate — which aborts the whole run, so nothing at
        // all got measured and the failure read as a crash rather than a report.
        // Missing elements now yield empty/zero values and the checks below say
        // which ones, which is the useful signal.
        const cs = el => (el ? getComputedStyle(el) : { borderRadius: '', gridTemplateColumns: '' });
        const box = el => (el ? el.getBoundingClientRect() : { height: 0, width: 0, left: 0, right: 0, top: 0, bottom: 0 });
        const q = s => document.querySelector(s);
        const txt = el => (el && el.textContent != null ? el.textContent : '');
        // borderRadius comes back as a shorthand: one value means all four
        // corners, two mean vertical/horizontal pairs.
        const radii = el => {
          if (!el) return [];
          const parts = cs(el).borderRadius.split(/\s+/).map(v => parseFloat(v));
          if (parts.length === 1) return [parts[0], parts[0], parts[0], parts[0]];
          if (parts.length === 2) return [parts[0], parts[1], parts[0], parts[1]];
          if (parts.length === 3) return [parts[0], parts[1], parts[2], parts[1]];
          return parts;
        };
        const out = {};

        out.statusText = txt(q('#st'));
        out.heroCounters = document.querySelectorAll('.hero-metrics, .hero .m').length;

        // The counters card and the split button are gone from the control page.
        // The numbers now sit next to each list on the lists page, and the hero
        // carries a plain start/stop button with a separate restart icon. Those
        // probes and their checks were dropped rather than repointed: there is
        // nothing on this screen to measure, and inventing a stand-in would only
        // assert that the stand-in exists.
        out.cardRadius = radii(q('.group'))[0];
        out.heroRadius = radii(q('.hero'))[0];
        out.titleLeft = Math.round(box(q('#app-title')).left);
        out.heroLeft = Math.round(box(q('.hero')).left);

        const sws = [...document.querySelectorAll('#sws .list-item')];
        out.swsFirstRadius = radii(sws[0]);
        out.swsLastRadius = radii(sws[sws.length - 1]);
        out.swsMiddleRadius = sws.length > 2 ? radii(sws[1]) : [];
        out.swsRows = sws.length;
        // The container holds the switches and, below them, the packet limits. The
        // conventions are about the switches, so count them separately instead of
        // asking whether *any* row has a description — the limits have one.
        out.swsSwitchRows = sws.filter(r => r.querySelector('input.switch')).length;
        out.swsSwitchIds = sws.map(r => {
          const sw = r.querySelector('input.switch');
          return sw ? sw.id : '';
        });
        out.swsSwitchWithSecondary = sws.filter(r => r.querySelector('input.switch') && r.querySelector('.li-secondary')).length;
        const vpnSw = document.getElementById('sw-vpn-pause');
        out.swsVpnChecked = vpnSw ? vpnSw.checked : null;
        out.swsHasIcons = sws.some(r => r.querySelector('.li-icon'));
        out.swsHeight = box(sws[0]).height;
        out.swsLastHeight = box(sws[sws.length - 1]).height;

        // The strategy row renders into #strategy-current; the doctor moved to the
        // diagnostics page and is not on this screen any more.
        const stratSpan = q('#strategy-current');
        out.strategyRowRadius = stratSpan ? radii(stratSpan.closest('.list-item'))[0] : undefined;

        // The only text field is the search bar, and it lives on the apps page —
        // hidden while this screen is up, so getBoundingClientRect returns 0. Read
        // the computed height instead: it is the layout value being pinned here.
        const searchBar = q('.search-bar');
        out.fieldHeight = searchBar ? parseFloat(cs(searchBar).height) : 0;
        out.fieldRadius = radii(searchBar);

        const modeChip = q('#mode-select');
        out.modeChipRadius = radii(modeChip)[0];
        out.modeChipExists = !!modeChip;

        const icons = [...document.querySelectorAll('svg.icon')];
        out.iconCount = icons.length;
        out.iconFill = icons.length ? cs(icons[0]).fill : '';
        out.iconStroke = icons.length ? cs(icons[0]).stroke : '';
        // Icons inside closed overlays (.fs-dialog, .sheet, .dialog-wrap, #layer) have no
        // box at all or are scaled away — only judge the ones that are actually on screen.
        out.zeroSizedIcons = icons
          .filter(i => i.getClientRects().length > 0)
          .filter(i => !i.closest('.sheet, .dialog-wrap, .fs-dialog, #layer, .segmented .seg:not(.on)'))
          .filter(i => { const b = box(i); return b.width < 8 || b.height < 8; }).length;
        out.visibleIcons = icons.filter(i => i.getClientRects().length > 0).length;

        // The palette must not be inline: an inline role cannot be overridden
        // from CSS, which is how the CSS palette silently became dead code.
        out.inlineRoleVars = (document.documentElement.getAttribute('style') || '').includes('--md-sys-color-');
        const tvEl = document.getElementById('theme-vars');
        out.themeVarsRule = (tvEl && tvEl.textContent ? tvEl.textContent : '').trim().slice(0, 6);

        // Generic overflow check on the containers that must never scroll sideways.
        out.overflow = ['.content', '.hero', '.group', '.nav-bar-inner'].map(sel => {
          const el = q(sel);
          return el ? Math.max(0, el.scrollWidth - el.clientWidth) : 0;
        });
        out.docOverflow = document.documentElement.scrollWidth - document.documentElement.clientWidth;

        // Bottom navigation destinations: verify 5 tabs including 'bench', untruncated labels >= 12px, and >= 48dp touch height.
        const navBtns = [...document.querySelectorAll('#nav-bar .nav-dest')];
        out.navPages = navBtns.map(b => b.dataset.page);
        out.navMinHeight = navBtns.length ? Math.min(...navBtns.map(b => box(b).height)) : 0;
        out.navClippedLabels = navBtns.filter(b => {
          const lbl = b.querySelector('.nav-label');
          return !lbl || (lbl.scrollWidth - lbl.clientWidth) > 1;
        }).map(b => b.dataset.page);
        out.navMinFontPx = navBtns.length ? Math.min(...navBtns.map(b => {
          const lbl = b.querySelector('.nav-label');
          return lbl ? parseFloat(cs(lbl).fontSize) : 0;
        })) : 0;

        // Every tappable thing should be at least 40px in one dimension.
        out.tinyTargets = [...document.querySelectorAll('.btn, .icon-btn, .seg, .switch, .checkbox')]
          .filter(el => { const b = box(el); return b.height > 0 && b.height < 32; }).length;

        return out;
      });

      // ── hero ──
      eq('Служба работает', geo.statusText, 'the service state is rendered from json-status');
      eq(0, geo.heroCounters, 'the hero carries no counters');
      eq(geo.heroLeft, geo.titleLeft, 'the app title aligns with the hero card margin');

      // ── shapes ──
      // Cards are .group on --shape-large (16dp) and the hero is on
      // --shape-extra-large (28dp). Both are M3 Expressive steps, which is what the
      // project targets; the old 12dp was the baseline card corner.
      eq(16, geo.cardRadius, 'cards use the 16dp corner (--shape-large)');
      eq(28, geo.heroRadius, 'the hero follows the extra-large corner (28dp)');
      eq(16, geo.strategyRowRadius, 'the strategy row is rounded (16dp, --shape-large)');
      eq('16,16,4,4', geo.swsFirstRadius.join(','), 'the first list row has 16dp outer corners');
      eq('4,4,16,16', geo.swsLastRadius.join(','), 'the last list row has 16dp outer corners');
      eq('4,4,4,4', geo.swsMiddleRadius.join(','), 'the middle list rows use 4dp inner corners');
      // #sws holds five service toggles (VPN pause moved here
      // from Settings, between autostart and IPv6).
      eq(5, geo.swsRows, 'the list holds five switch rows');
      eq(5, geo.swsSwitchRows, 'all five of those rows are switches');
      eq('sw-autostart,sw-vpn-pause,sw-ipv6-enabled', geo.swsSwitchIds.slice(0, 3).join(','),
        'VPN pause sits between autostart and IPv6 on the main page');
      eq(true, geo.swsVpnChecked, 'the VPN pause row reads vpn_pause from json-status');
      eq(false, geo.swsHasIcons, 'switch rows carry no leading icons');
      eq(0, geo.swsSwitchWithSecondary, 'service switch rows stay single-line');
      eq(56, geo.swsHeight, 'service switch rows are single-line (56dp)');
      eq(56, geo.swsLastHeight, 'the last service switch row is also 56dp');

      // ── fields, segmented ──
      // The only text field on this screen is the search bar: 56dp tall and a pill,
      // which is the M3 search-bar spec rather than the filled-field one.
      eq(56, geo.fieldHeight, 'the search bar is 56dp tall');
      eq('9999,9999,9999,9999', geo.fieldRadius.join(','), 'the search bar is a pill (M3 search bar)');
      truthy(geo.modeChipExists, 'the mode control renders as an MD3 dropdown chip');
      truthy(geo.modeChipRadius >= 8, 'the mode dropdown chip is rounded (--shape-small / --shape-corner-full)');

      // ── icons ──
      truthy(geo.iconCount > 10, `${geo.iconCount} icons are rendered`);
      truthy(/rgb/.test(geo.iconFill) && geo.iconFill !== 'none', 'icons paint with currentColor (Material Symbols)');
      truthy(geo.visibleIcons > 10, `${geo.visibleIcons} icons are visible`);
      if (geo.zeroSizedIcons > 0) process.stdout.write('   DEBUG zero sized: ' + JSON.stringify(geo.zeroSizedIconsList) + '\n');
      eq(0, geo.zeroSizedIcons, 'no visible icon collapsed to zero size');

      // ── colour roles stay themable from CSS ──
      truthy(!geo.inlineRoleVars, 'no colour role is applied as an inline style');
      eq(':root{', geo.themeVarsRule, 'the generated palette lives in its own <style>');
      await page.addStyleTag({ content: ':root{--md-sys-color-primary:rgb(1, 2, 3);}' });
      const overridden = await page.evaluate(() =>
        getComputedStyle(document.documentElement).getPropertyValue('--md-sys-color-primary').trim());
      eq('rgb(1, 2, 3)', overridden, 'a plain CSS rule can override a colour role');

      // ── overflow & navigation bar ──
      eq('0,0,0,0', geo.overflow.join(','), 'no container overflows horizontally');
      eq(0, geo.docOverflow, 'the document does not scroll sideways');
      eq('control,lists,logs,config,bench', geo.navPages.join(','), 'bottom navigation includes all 5 tabs ending with bench');
      eq('', geo.navClippedLabels.join(','), 'all bottom navigation labels fit without truncation');
      truthy(geo.navMinFontPx >= 12, `navigation label font (${geo.navMinFontPx}px) meets 12px floor`);
      truthy(geo.navMinHeight >= 48, `navigation touch targets (${Math.round(geo.navMinHeight)}dp) meet 48dp floor`);
      eq(0, geo.tinyTargets, 'no tappable control is below 32dp tall');

      await ctx.close();
    }
  }

  // Behaviour does not depend on the viewport or the theme, so it runs once
  // instead of inside the loop above. That loop exists to measure geometry, and
  // repeating these checks in all six of its passes only made the suite slower.
  {
    const ctx = await browser.newContext({
      viewport: { width: 467, height: 900 }, deviceScaleFactor: 2.31,
      isMobile: true, hasTouch: true,
    });
    await ctx.addInitScript(STUB);
    const page = await ctx.newPage();
    await page.goto(INDEX, { waitUntil: 'load' });
    await page.waitForTimeout(700);

    // ── the package search must not shell out per keystroke ──
    // Every ctl call is a process on the device, and drawPk() used to re-read
    // apps.list on each one. ctl() quotes every argument, so match on the
    // pieces rather than on 'get-list apps'.
    const listReads = () => page.evaluate(() =>
      window.__calls.filter(c => c.indexOf('get-list') >= 0 && c.indexOf('apps') >= 0).length);

    // The apps page has to be on screen: a hidden input cannot be typed into.
    await page.evaluate(() => {
      document.querySelectorAll('.page').forEach(s => s.classList.toggle('active', s.dataset.page === 'apps'));
    });
    await page.waitForTimeout(150);

    await page.evaluate(() => { window.__calls = []; });
    await page.evaluate(() => loadPk());
    await page.waitForTimeout(400);
    eq(1, await listReads(), 'opening the package list reads apps.list exactly once');
    const listed = await page.evaluate(() => document.querySelectorAll('#pk input[data-pkg]').length);
    eq(4, listed, 'the package list is rendered');

    const selRadii = await page.evaluate(() => {
      const getRadii = el => {
        const parts = getComputedStyle(el).borderRadius.split(/\s+/).map(v => parseFloat(v));
        if (parts.length === 1) return [parts[0], parts[0], parts[0], parts[0]];
        if (parts.length === 2) return [parts[0], parts[1], parts[0], parts[1]];
        if (parts.length === 3) return [parts[0], parts[1], parts[2], parts[1]];
        return parts;
      };
      return [...document.querySelectorAll('#pk .list-item.selected')].map(getRadii);
    });
    eq('16,16,4,4', selRadii[0].join(','), 'first selected app has rounded top corners and container bottom');
    eq('4,4,16,16', selRadii[1].join(','), 'last selected app has container top and rounded bottom corners');

    await page.evaluate(() => { window.__calls = []; });
    await page.evaluate(() => { document.getElementById('pf').value = ''; });
    await page.evaluate(() => {
      window.__renders = 0;
      new MutationObserver(() => { window.__renders++; })
        .observe(document.getElementById('pk'), { childList: true });
    });
    await page.type('#pf', 'com.example', { delay: 20 });
    await page.waitForTimeout(400);
    eq(0, await listReads(), 'typing in the search does not re-read apps.list');
    const renders = await page.evaluate(() => window.__renders);
    truthy(renders === 1, `eleven keystrokes caused ${renders} re-render(s), not eleven`);
    const filtered = await page.evaluate(() => document.querySelectorAll('#pk input[data-pkg]').length);
    eq(2, filtered, 'the filter still narrows the list to the final query');

    // ── an import name cannot escape its onclick handler ──
    // Escaping for HTML alone is not enough: the attribute decoder turns
    // &#39; back into a quote before the JS parser sees the string, so the
    // value has to be quoted for JS first (see jsArg in index.html).
    await page.evaluate(() => {
      window.__pwned = undefined;
      document.querySelectorAll('.page').forEach(s => s.classList.toggle('active', s.dataset.page === 'config'));
    });
    await page.waitForTimeout(150);
    await page.evaluate(() => loadImports());
    await page.waitForTimeout(300);
    eq(1, await page.evaluate(() => document.querySelectorAll('#impList .li-primary').length),
      'the hostile import name is rendered as a row');
    const menuOpened = await page.evaluate(() => {
      const b = document.querySelector('#impList button[aria-haspopup="menu"]');
      if (!b) return false;
      b.click();
      return true;
    });
    truthy(menuOpened, 'the import actions menu button is present and clickable');
    await page.waitForTimeout(150);
    const deleteClicked = await page.evaluate(() => {
      const items = [...document.querySelectorAll('.menu button.mi')];
      const del = items.find(el => /Удалить/.test(el.textContent));
      if (!del) return false;
      del.click();
      return true;
    });
    truthy(deleteClicked, 'the import actions menu has a Delete item');
    await page.waitForTimeout(250);
    await page.evaluate(() => { if (typeof dialogResolve === 'function') dialogResolve(false); });
    await page.waitForTimeout(100);
    eq(undefined, await page.evaluate(() => window.__pwned),
      'clicking the delete button does not run the name as code');

    // ── a superseded dialog resolves instead of hanging ──
    // One dialog is on screen at a time but each call has its own promise, so
    // opening a second one used to overwrite dialogCb and leave the first
    // waiting forever — a fast double tap was enough.
    const dialogs = await page.evaluate(async () => {
      const race = p => Promise.race([p, new Promise(r => setTimeout(() => r('TIMEOUT'), 400))]);
      const first = mdDialog({ title: 'first', text: 'a' });
      const second = mdDialog({ title: 'second', text: 'b' });
      const firstResult = await race(first);
      const onScreen = document.getElementById('d-title').textContent;
      dialogResolve(false);
      const secondResult = await race(second);
      return { firstResult, secondResult, onScreen };
    });
    eq(null, dialogs.firstResult, 'the superseded dialog resolves as dismissed (null), not never');
    eq('second', dialogs.onScreen, 'the newer dialog is the one on screen');
    eq(false, dialogs.secondResult, 'and it resolves when dismissed');

    // ── reopening the theme sheet re-syncs it with the current state ──
    // The drawThemeUI() in openMonetModal() looks like a duplicate of the one
    // in applyTheme(), and it is not: applyTheme() redraws on change, this one
    // re-syncs on open. The difference shows on the hex field, which can hold
    // a half-typed value that was never applied — currentSeed only changes on
    // six characters. This check exists to stop the call being "cleaned up".
    const sheet = await page.evaluate(async () => {
      const wait = () => new Promise(r => setTimeout(r, 80));
      openMonetModal(); await wait();
      const field = document.getElementById('custom-hex-input');
      field.value = 'abc';
      field.dispatchEvent(new Event('input', { bubbles: true }));
      const typed = field.value;
      closeSheet(); await wait();
      openMonetModal(); await wait();
      const reopened = field.value;
      closeSheet(); await wait();
      return { typed, reopened };
    });
    eq('abc', sheet.typed, 'a half-typed hex value stays in the field while the sheet is open');
    truthy(sheet.reopened !== sheet.typed, 'reopening the sheet discards the half-typed value');
    truthy(/^[0-9A-F]{6}$/.test(sheet.reopened), 'the field shows the current seed again');

    // ── the handlers that quote their arguments still pass them through ──
    // setMode, setThemeMode, applyMonet and setp now take their value through
    // jsArg(), so the argument reaches them as a JS string literal rather than a
    // bare word. These three clicks check that the value survives the trip.
    const modeControl = await page.evaluate(() => ({
      segments: document.querySelectorAll('#mode button.seg').length,
      dropdown: !!document.querySelector('#mode-select')
    }));
    eq(0, modeControl.segments, 'the lists mode control is no longer a segmented group');
    truthy(modeControl.dropdown, 'it is the mode dropdown instead');
    const handlers = await page.evaluate(async () => {
      const wait = () => new Promise(r => setTimeout(r, 150));
      // #mode is filled by renderMode(), which runs when the lists page is shown.
      document.querySelectorAll('.page').forEach(s => s.classList.toggle('active', s.dataset.page === 'lists'));
      await wait();
      if (typeof renderMode === 'function') renderMode();
      if (typeof renderListFiles === 'function') renderListFiles();
      await wait();
      window.__calls = [];
      const chip = document.querySelector('#mode-select');
      if (chip) chip.click();
      // The dropdown is built synchronously by openModeMenu(); pick a value that
      // differs from the stubbed current mode so the call cannot be a no-op.
      const item = [...document.querySelectorAll('.menu .mi')].find(b => b.textContent.trim() === 'all');
      if (item) item.click();
      await wait();
      const modeCall = window.__calls.find(c => c.indexOf('set-mode') >= 0) || '';
      if (typeof closeMenu === 'function') closeMenu();
      window.__calls = [];
      const sw = document.querySelector('#sws input.switch');
      if (sw) sw.click();
      await wait();
      const swCall = window.__calls.filter(c => c.indexOf("'set'") >= 0)[0] || '';
      return { modeCall, swCall };
    });
    // ctl() quotes every argument, so the recorded command reads
    // `sh '…/nfqws2-ctl' 'set-mode' 'auto'` — match on the quoted pieces.
    truthy(handlers.modeCall.indexOf("'set-mode'") >= 0 && handlers.modeCall.indexOf("'all'") >= 0,
      `a mode dropdown item reaches setMode() with its value intact (saw: ${handlers.modeCall || 'no call'})`);
    truthy(handlers.swCall.indexOf("'set'") >= 0 && handlers.swCall.indexOf('AUTOSTART') >= 0,
      `a switch row reaches setp() with its key intact (saw: ${handlers.swCall || 'no call'})`);

    // Stopping the calibration run has to cancel it on the device: a local flag
    // alone would leave the ctl process probing with the uid-0 include rule up.
    const bench = await page.evaluate(async () => {
      const originalCtlx = ctlx, originalPage = currentPage, originalSMS = SMS;
      const started = [];
      ctlx = args => {
        started.push(args[0]);
        return args[0] === 'probe-cancel' ? Promise.resolve({ code: 0, out: '', err: '' }) : new Promise(() => {});
      };
      if (!SMS) SMS = { active: 1, view: 'wifi-1', offline: 0, learn: 1, nets: [{ id: 'wifi-1', label: 'Home', sites: 0, ok: 0, err: 0, current: 1 }], variants: {}, problems: [] };
      currentPage = 'smart';
      renderSmart();
      toggleSmartBench();                       // start, never resolves
      await new Promise(r => setTimeout(r, 0));
      await toggleSmartBench();                 // stop
      const badge = smartBenchBadgeText;
      const domBadge = document.getElementById('smart-bench-badge')?.textContent?.trim() || '';
      ctlx = originalCtlx;
      SMS = originalSMS;
      currentPage = originalPage;
      renderSmart();
      return { started, badge, domBadge };
    });
    truthy(bench.started.indexOf('smart-bench') >= 0 && bench.started.indexOf('probe-cancel') >= 0,
      `stopping the calibration run cancels it on the device (saw: ${bench.started.join(', ') || 'no call'})`);
    eq('Остановлено', bench.badge, 'and the badge says so');
    eq('Остановлено', bench.domBadge, 'and the DOM badge renders the stopped status');

    const swatch = await page.evaluate(async () => {
      const wait = () => new Promise(r => setTimeout(r, 120));
      const before = currentSeed;
      openMonetModal(); await wait();
      const b = document.querySelector('#palette-grid button:not(.on)') || document.querySelector('#palette-grid button');
      if (!b) return { clicked: false };
      b.click(); await wait();
      closeSheet();
      return { clicked: true, before, after: currentSeed };
    });
    truthy(swatch.clicked && /^#[0-9a-f]{6}$/.test(swatch.after) && swatch.after !== swatch.before,
      'a palette swatch reaches applyMonet() and changes the seed');

    const containerStyle = await page.evaluate(async () => {
      const getRadii = el => {
        const parts = getComputedStyle(el).borderRadius.split(/\s+/).map(v => parseFloat(v));
        if (parts.length === 1) return [parts[0], parts[0], parts[0], parts[0]];
        if (parts.length === 2) return [parts[0], parts[1], parts[0], parts[1]];
        if (parts.length === 3) return [parts[0], parts[1], parts[2], parts[1]];
        return parts;
      };
      const row = document.querySelector('#sws .list-item');
      return { onRadius: row ? getRadii(row) : null };
    });
    truthy(containerStyle.onRadius, 'list item found in #sws');
    eq('16,16,4,4', containerStyle.onRadius.join(','), 'containers stacked corners are active by default');

    const benchSel = await page.evaluate(async () => {
      const wait = ms => new Promise(r => setTimeout(r, ms));
      const origPage = currentPage;
      const navBtn = document.querySelector('#nav-bar .nav-dest[data-page="bench"]');
      if (!navBtn) return { error: 'missing bottom nav button for bench' };
      const navLabel = navBtn.querySelector('.nav-label')?.textContent?.trim() || '';
      navBtn.click();
      await wait(160);
      const ctrlPage = document.querySelector('section.page[data-page="control"]');
      const smartPage = document.querySelector('section.page[data-page="smart"]');
      const testPageRemoved = !document.querySelector('section.page[data-page="test"]') && !PAGE_META.test;
      navigate('settings');
      renderSettings(true);
      const settingsHasTestRow = !![...document.querySelectorAll('#settings-body .list-item')].find(el => (el.getAttribute('onclick') || '').indexOf("'test'") >= 0);
      navigate('bench');
      await wait(160);
      const benchPage = document.querySelector('section.page[data-page="bench"]');
      const benchBlock = document.getElementById('bench-block');
      const testBlock = document.getElementById('test-block');
      const domBlock = document.getElementById('test-sec-domain');
      const inBenchPage = !!(benchPage && benchBlock && benchPage.contains(benchBlock) && benchPage.classList.contains('active') && !benchBlock.hidden);
      const testInBenchPage = !!(benchPage && testBlock && benchPage.contains(testBlock) && testBlock.hidden);
      const domainInBenchPage = !!(benchPage && domBlock && benchPage.contains(domBlock) && domBlock.hidden);
      selectBenchTab('reachability');
      const reachShown = !!(testBlock && !testBlock.hidden && benchBlock.hidden && domBlock.hidden);
      selectBenchTab('domain');
      const domShown = !!(domBlock && !domBlock.hidden && benchBlock.hidden && testBlock.hidden);
      const subtabTiny = [...document.querySelectorAll('#bench-subtabs .chip')].filter(b => b.getBoundingClientRect().height < 32).length;
      const noDomainSubtab = typeof TEST_TABS !== 'undefined' && !TEST_TABS.some(x => x[0] === 'domain');
      const notInControl = !!(ctrlPage && benchBlock && !ctrlPage.contains(benchBlock));
      const notInSmart = !!(smartPage && benchBlock && !smartPage.contains(benchBlock));
      const appTitle = document.getElementById('app-title')?.textContent?.trim() || '';
      const navAriaCur = navBtn.getAttribute('aria-current') || '';
      const fastChecked = !!document.getElementById('bench-fast-toggle')?.checked;
      const beforeSummary = document.getElementById('bench-select-summary')?.textContent?.trim() || '';
      const row = document.getElementById('bench-select-row');
      if (!row) return { error: 'missing bench-select-row' };
      row.click();
      await wait(140);
      const sheetOpen = document.getElementById('bench-select-sheet')?.classList.contains('open');
      const sheetEl = document.getElementById('bench-select-sheet');
      const sheetOverflow = sheetEl ? (sheetEl.scrollWidth - sheetEl.clientWidth) : -1;
      const searchEl = document.getElementById('bench-select-search');
      if (searchEl) {
        searchEl.value = 'alt13';
        onBenchSelectSearchInput('alt13');
      }
      const filteredRows = document.querySelectorAll('#bench-select-list input[data-bs]').length;
      benchSelectCurrent();
      await wait(30);
      applyBenchSelect();
      await wait(80);
      const afterSummary = document.getElementById('bench-select-summary')?.textContent?.trim() || '';
      const closedListHtml = document.getElementById('bench-select-list')?.innerHTML || '';
      const savedRaw = localStorage.getItem('nfq_bench_strats');
      saveBenchSelection(null);
      renderBenchSelectSummary();
      dcOpenAdaptiveBench();
      await wait(40);
      const adaptiveReturnedToStrats = !!(benchBlock && !benchBlock.hidden && testBlock.hidden && domBlock.hidden);
      const afterDcNav = currentPage;
      navigate(origPage || 'control');
      await wait(60);
      return {
        navLabel, navAriaCur, appTitle, inBenchPage, testPageRemoved, settingsHasTestRow,
        testInBenchPage, domainInBenchPage, reachShown, domShown, subtabTiny, noDomainSubtab,
        notInControl, notInSmart, adaptiveReturnedToStrats, fastChecked, beforeSummary, sheetOpen,
        sheetOverflow, filteredRows, afterSummary, closedListHtml, savedRaw, afterDcNav
      };
    });
    truthy(!benchSel.error, benchSel.error || 'Testing tab button exists in bottom nav');
    eq('Тестирование', benchSel.navLabel, 'bottom nav item is labeled Тестирование');
    eq('page', benchSel.navAriaCur, 'clicking Testing nav item sets aria-current="page"');
    eq('Тестирование', benchSel.appTitle, 'app bar title updates to Тестирование');
    eq('bench', benchSel.afterDcNav, 'dcOpenAdaptiveBench navigates to bench tab');
    truthy(benchSel.testPageRemoved, 'separate child page test is completely removed');
    eq(false, benchSel.settingsHasTestRow, 'Settings no longer contains Reachability check row');
    truthy(benchSel.inBenchPage, '#bench-block renders inside dedicated active bench page');
    truthy(benchSel.testInBenchPage, '#test-block lives inside bench page');
    truthy(benchSel.domainInBenchPage, '#test-sec-domain lives inside bench page');
    truthy(benchSel.reachShown && benchSel.domShown, 'bench subtabs toggle between strategies, reachability, and domain views');
    eq(0, benchSel.subtabTiny, 'all #bench-subtabs chips meet >= 32dp height');
    truthy(benchSel.adaptiveReturnedToStrats, 'dcOpenAdaptiveBench activates strategies subtab inside bench');
    truthy(benchSel.noDomainSubtab, 'TEST_TABS no longer lists removed domain entry');
    truthy(benchSel.notInControl, '#bench-block is removed from Control page');
    truthy(benchSel.notInSmart, '#bench-block is not inside Smart page');
    truthy(benchSel.fastChecked, 'Fast mode toggle is enabled by default');
    truthy(/^Все доступные/.test(benchSel.beforeSummary), `initial summary shows all strategies (${benchSel.beforeSummary})`);
    truthy(benchSel.sheetOpen, 'clicking #bench-select-row opens #bench-select-sheet');
    eq(0, benchSel.sheetOverflow, '#bench-select-sheet renders without horizontal overflow');
    eq(1, benchSel.filteredRows, 'search narrows strategy list to exact match alt13');
    eq('["alt13"]', benchSel.savedRaw, 'selected subset persists in localStorage');
    eq('Выбрано 1: alt13', benchSel.afterSummary, 'summary updates immediately after Apply');
    eq('', benchSel.closedListHtml, 'closing #bench-select-sheet clears checkbox DOM rows');

    await ctx.close();
  }

  // ── repeated reachability check ─────────────────────────────────────────
  // The second run must start from an empty screen: rows of the first run used
  // to stay, the new ones were appended below them with the same ids, and the
  // results landed in the old rows.
  {
    sect('reachability check run twice');
    const RUNS = [
      ['tool\tcurl', 'H\t0\ta.example', 'H\t1\tb.example', 'H\t2\tc.example',
       'R\t0\t1\tok 10', 'R\t1\t1\tfail drop', 'R\t2\t1\tok 30',
       'T16\t0\tHetzner\t1.1.1.1\t443\tclean\t20ms', 'T16\t1\tOVH\t2.2.2.2\t443\tdetected\t16KB',
       'DNS_DOT\t0\told.test=192.0.2.10\tb.test=192.0.2.11\tc.test=192.0.2.12',
       'DNS\t0\tGoogle\t8.8.8.8\tok\tok\tanswered\tok\tOK', 'done'],
      ['tool\tcurl', 'H\t0\tz.example', 'H\t1\ty.example',
       'R\t1\t1\tok 5', 'R\t0\t1\tok 7',
       'T16\t0\tCloudflare\t3.3.3.3\t443\tclean\t9ms',
       'DNS_DOT\t1\tone.test=192.0.2.1\ttwo.test=nxdomain\tthree.test=timeout',
       'DNS\t0\tQuad9\t9.9.9.9\tfail\tnone\tskip\tunknown\t-',
       'DNS\t1\tYandex\t77.88.8.8\tok\tnone\tpartial\tok\tOK', 'done'],
    ];
    const ctx = await browser.newContext({ viewport: { width: 400, height: 900 } });
    await ctx.addInitScript(STUB);
    await ctx.addInitScript(`(function(){
      var runs = ${JSON.stringify(RUNS)}, n = 0, base = window.ksu.exec;
      window.ksu.exec = function(cmd, opts, cb){
        var net = cmd.indexOf('net-info') >= 0;
        if (cmd.indexOf('probe-dpi') < 0 && !net) return base.apply(this, arguments);
        var id = typeof cb === 'string' ? cb : opts;
        var out = net ? 'NET\\t5.18.158.84\\tRU\\tZ-Telecom\\tAS41733\\twlan0\\t192.168.1.1\\t8.8.8.8\\trunning\\talt13'
                      : runs[Math.min(n++, runs.length - 1)].join('\\n');
        setTimeout(function(){ if (window[id]) window[id](0, out, ''); }, 0);
        return 'job';
      };
    })();`);
    const page = await ctx.newPage();
    const pageErrors = [];
    page.on('pageerror', e => pageErrors.push(e.message));
    await page.goto(INDEX, { waitUntil: 'load' });
    await page.waitForTimeout(500);
    const snap = () => page.evaluate(() => {
      const rows = sel => [...document.querySelectorAll(sel + ' > .list-item')].map(r => r.querySelector('.li-primary').textContent.trim());
      return {
        web: rows('#tr'), tcp: rows('#test-tcp16-list'), dns: rows('#test-dns-list'),
        rec: document.querySelector('#test-recommendation')?.hidden ? '' : document.querySelector('#test-recommendation .badge')?.textContent.trim(),
        webTrail: [...document.querySelectorAll('#tr .li-trail')].map(e => e.textContent),
        report: Object.keys(webResults).length + '/' + Object.keys(dnsResults).length,
      };
    });
    await page.evaluate(async () => {
      navigate('bench');
      selectBenchTab('reachability');
      await runTest();
    });
    const first = await snap();
    eq('a.example,b.example,c.example', first.web.join(','), 'the first run lists its hosts');
    await page.evaluate(async () => {
      navigate('bench');
      selectBenchTab('reachability');
      await runTest();
    });
    const second = await snap();
    eq('z.example,y.example', second.web.join(','), 'the second run shows only its own hosts, in order');
    eq('1/1,1/1', second.webTrail.join(','), 'the results land in the new rows');
    eq('Cloudflare (3.3.3.3)', second.tcp.join(','), 'TCP 16-20KB rows are replaced');
    eq('Quad9 (9.9.9.9),Yandex (77.88.8.8)', second.dns.join(','), 'DNS rows are replaced');
    truthy(second.rec && second.rec.length > 0, 'strategy recommendation badge is displayed on completion');
    eq('2/2', second.report, 'the report holds only the second run');
    const summary = page.locator('#dnsrow1 .dot-answers summary');
    await summary.click({timeout:5000});
    truthy((await summary.boundingBox()).height >= 48, 'DoT disclosure retains a full touch target');
    const details = await page.locator('#dnsrow1 .dot-answers').innerText();
    truthy(details.includes('one.test — 192.0.2.1') && details.includes('two.test — NXDOMAIN') && details.includes('Timeout'), 'DoT details follow the right resolver');
    eq(0, await page.locator('#dnsrow0 .dot-answers').count(), 'no stale DoT answers survive a new sweep');
    truthy(await page.evaluate(() => $('dnsrow1').scrollWidth <= $('dnsrow1').clientWidth), 'expanded DoT addresses fit the mobile row');
    const card = await page.evaluate(() => [document.getElementById('net-ip').textContent, document.getElementById('net-isp').textContent]);
    eq('5.18.158.84 (RU)', card[0], 'the network card shows the IP');
    eq('Z-Telecom · AS41733 · DNS: 8.8.8.8', card[1], 'the network card shows provider, AS and DNS');
    eq(0, pageErrors.length, 'no page errors' + (pageErrors.length ? ': ' + pageErrors.join('; ') : ''));
    await ctx.close();
  }

  // ── domain check discriminator & stability probe layout ─────────────────
  {
    sect('domain discriminator and stability probe layout');
    const ctx = await browser.newContext({ viewport: { width: 360, height: 800 } });
    await ctx.addInitScript(STUB);
    await ctx.addInitScript(`(function(){
      var base = window.ksu.exec;
      window.ksu.exec = function(cmd, opts, cb){
        var id = typeof cb === 'string' ? cb : opts;
        if (cmd.indexOf('domain-check') >= 0) {
          var out = [
            'MODE\\tauto',
            'IP\\t198.18.0.5',
            'REAL_IP\\t104.21.5.7',
            'DNS_POISON\\t104.21.5.7',
            'R\\t1\\tfail drop',
            'R\\t2\\tfail drop',
            'R\\t3\\tfail drop',
            'DISC\\tip_drop',
            'ASSET\\tfreeze\\t/app.js\\t15360',
            'K\\tskip',
            'done'
          ].join('\\n');
          setTimeout(function(){ if (window[id]) window[id](0, out, ''); }, 0);
          return 'job';
        }
        if (cmd.indexOf('probe-stability') >= 0) {
          var stab = [
            'tool\\tcurl',
            'STAB_START\\tyoutube.com\\t30\\trunning',
            'STAB_WIN\\t1-10\\t10\\t0',
            'STAB_WIN\\t11-20\\t2\\t8',
            'STAB_WIN\\t21-30\\t0\\t10',
            'STAB_DONE\\tadaptive\\t12\\t18\\t13'
          ].join('\\n');
          setTimeout(function(){ if (window[id]) window[id](0, stab, ''); }, 0);
          return 'job';
        }
        return base.apply(this, arguments);
      };
    })();`);
    const page = await ctx.newPage();
    const pageErrors = [];
    page.on('pageerror', e => pageErrors.push(e.message));
    await page.goto(INDEX, { waitUntil: 'load' });
    await page.waitForTimeout(400);

    const domRes = await page.evaluate(async () => {
      navigate('bench');
      selectBenchTab('domain');
      document.getElementById('dc-q').value = 'youtube.com';
      await runDomainCheck();
      const resHtml = document.getElementById('dc-res').innerHTML;
      const stabBtn = document.getElementById('dc-stab-btn');
      const stabBtnOk = !!stabBtn && stabBtn.getBoundingClientRect().height >= 32;
      if (stabBtn) await dcToggleStability('youtube.com');
      const stabBox = document.getElementById('dc-stab-box');
      const stabHtml = stabBox ? stabBox.innerHTML : '';
      const overflow = document.documentElement.scrollWidth - document.documentElement.clientWidth;
      const tiny = [...document.querySelectorAll('#test-sec-domain .btn')].filter(b => b.offsetParent !== null && b.getBoundingClientRect().height < 32).length;
      return { resHtml, stabBtnOk, stabHidden: stabBox ? stabBox.hidden : true, stabHtml, overflow, tiny };
    });

    truthy(domRes.resHtml.includes('104.21.5.7') && domRes.resHtml.includes('Дискриминатор маршрута'), 'domain-check renders real DoH IP and discriminator row');
    truthy(domRes.resHtml.includes('Блокировка DNS (NXDOMAIN/отказ)') && domRes.resHtml.includes('SPA-ассет обрывается (15 КБ)'), 'domain-check renders DNS_POISON and SPA asset freeze rows');
    truthy(domRes.stabBtnOk, 'stability probe button exists and meets >= 32dp touch target');
    truthy(!domRes.stabHidden && domRes.stabHtml.includes('Адаптивный ТСПУ'), 'stability card opens with adaptive TSPU verdict');
    truthy(domRes.stabHtml.includes('1-10') && domRes.stabHtml.includes('11-20') && domRes.stabHtml.includes('21-30'), '10s window pills render inside stability card');
    eq(0, domRes.overflow, 'domain section in bench renders with 0 horizontal overflow on 360px viewport');
    eq(0, domRes.tiny, 'all action buttons in domain section are >= 32dp');
    eq(0, pageErrors.length, 'no page errors on domain discriminator & stability flow');
    await ctx.close();
  }

  // ── touch gestures across all 5 top-level tabs ───────────────────────────
  {
    sect('touch gestures across all 5 top-level tabs');
    const ctx = await browser.newContext({ viewport: { width: 360, height: 800 }, hasTouch: true, isMobile: true });
    await ctx.addInitScript(STUB);
    const page = await ctx.newPage();
    const cdp = await ctx.newCDPSession(page);
    await page.goto(INDEX, { waitUntil: 'load' });
    await page.waitForTimeout(450);

    const shortLayout = await page.evaluate(async () => {
      const wait = ms => new Promise(r => setTimeout(r, ms));
      const res = {};
      for (const tab of ['config', 'bench']) {
        navigate(tab);
        await wait(360);
        const cnt = document.getElementById('content').getBoundingClientRect();
        const sc = document.getElementById('scroller');
        const lowTarget = document.elementFromPoint(180, 660);
        res[tab] = {
          contentBottom: Math.round(cnt.bottom),
          scrollerClientH: sc.clientHeight,
          scrollerScrollGap: sc.scrollHeight - sc.clientHeight,
          lowBlocked: lowTarget ? swipeBlocked(lowTarget) : true,
          lowStretchOk: !!(lowTarget && lowTarget.closest('#scroller, #content')),
          touchAction: getComputedStyle(sc).touchAction
        };
      }
      navigate('control');
      await wait(360);
      return res;
    });
    for (const tab of ['config', 'bench']) {
      truthy(shortLayout[tab].contentBottom >= shortLayout[tab].scrollerClientH - 2, `${tab} #content spans full viewport height`);
      truthy(shortLayout[tab].scrollerScrollGap <= 1, `${tab} adds no spurious vertical scrollbar`);
      eq(false, shortLayout[tab].lowBlocked, `${tab} lower thumb zone allows horizontal swipe`);
      truthy(shortLayout[tab].lowStretchOk, `${tab} lower thumb zone allows vertical overscroll stretch`);
      eq('pan-y pinch-zoom', shortLayout[tab].touchAction, `${tab} supports vertical pan and pinch zoom`);
    }

    const expectedFwd = ['lists', 'logs', 'config', 'bench'];
    for (const nextTab of expectedFwd) {
      await dispatchSwipe(cdp, 300, 660, 60, 660);
      await page.waitForTimeout(420);
      eq(nextTab, await page.evaluate(() => currentPage), `lower thumb-zone swipe reaches ${nextTab}`);
    }
    for (const prevTab of ['config', 'logs', 'lists', 'control']) {
      await dispatchSwipe(cdp, 60, 660, 300, 660);
      await page.waitForTimeout(420);
      eq(prevTab, await page.evaluate(() => currentPage), `reverse lower thumb-zone swipe returns to ${prevTab}`);
    }

    // Upper card-surface swipe on bench (y = 200) must also switch cleanly
    await page.evaluate(() => navigate('bench'));
    await page.waitForTimeout(400);
    await dispatchSwipe(cdp, 70, 200, 290, 200);
    await page.waitForTimeout(420);
    eq('config', await page.evaluate(() => currentPage), 'card-surface touch swipe on bench returns to config');
    // Reachability & Domain subtabs inside bench keep lower thumb-zone swipes working too
    for (const sub of ['reachability', 'domain']) {
      await page.evaluate(s => { navigate('bench'); selectBenchTab(s); }, sub);
      await page.waitForTimeout(380);
      await dispatchSwipe(cdp, 60, 660, 300, 660);
      await page.waitForTimeout(420);
      eq('config', await page.evaluate(() => currentPage), `bench ${sub} subtab swipe returns to config`);
    }
    await ctx.close();

    // The leading rail occupies the left edge. Swipe the gutter beside it.
    const lCtx = await browser.newContext({ viewport: { width: 1360, height: 720 }, hasTouch: true, isMobile: true });
    await lCtx.addInitScript(STUB);
    const lPage = await lCtx.newPage();
    const lCdp = await lCtx.newCDPSession(lPage);
    await lPage.goto(INDEX, { waitUntil: 'load' });
    await lPage.waitForTimeout(450);
    await lPage.evaluate(() => navigate('bench'));
    await lPage.waitForTimeout(400);
    const gutterX = await lPage.evaluate(() => {
      const x = ($('scroller').getBoundingClientRect().left + $('content').getBoundingClientRect().left) / 2;
      const t = document.elementFromPoint(x, 400);
      return t && t.id === 'scroller' && !swipeBlocked(t) ? x : 0;
    });
    truthy(gutterX > 0, 'landscape outer scroller gutter allows horizontal swipe on bench');
    await dispatchSwipe(lCdp, gutterX, 400, gutterX + 296, 400);
    await lPage.waitForTimeout(420);
    eq('config', await lPage.evaluate(() => currentPage), 'landscape outer gutter swipe moves bench -> config');
    await lCtx.close();
  }

  // EN locale smoke & page/overlay navigation checks
  {
    sect('EN locale and overlay navigation');
    const eCtx = await browser.newContext({ viewport: { width: 400, height: 900 }, deviceScaleFactor: 2.7, isMobile: true, hasTouch: true });
    await eCtx.addInitScript(`try{localStorage.setItem('nfq_lang','en');}catch(e){}`);
    await eCtx.addInitScript(STUB);
    const ePage = await eCtx.newPage();
    const errs = [];
    ePage.on('pageerror', e => errs.push(e.message));
    await ePage.goto(INDEX, { waitUntil: 'load' });
    await ePage.waitForTimeout(350);
    for (const p of ['lists', 'logs', 'config', 'bench', 'control']) {
      await ePage.evaluate(t => navigate(t), p);
      await ePage.waitForTimeout(180);
    }
    await ePage.evaluate(() => openSlideEditor('list', 'user'));
    await ePage.waitForTimeout(220);
    await ePage.evaluate(() => openEditorSearch());
    await ePage.waitForTimeout(100);
    await ePage.keyboard.press('Escape');
    await ePage.waitForTimeout(120);
    truthy(await ePage.evaluate(() => $('editor-panel').classList.contains('open')), 'Escape in editor search closes search without closing slide editor');
    await ePage.keyboard.press('Escape');
    await ePage.waitForTimeout(220);
    truthy(await ePage.evaluate(() => !$('editor-panel').classList.contains('open')), 'second Escape closes slide editor cleanly');
    eq(0, errs.length, 'no page errors across EN locale navigation and Escape overlay dismissal');
    const saved = await ePage.evaluate(async () => {
      let release;
      const bridge = withBusy;
      withBusy = () => new Promise(resolve => { release = resolve; });
      await openEditorWith({target:'conf', title:'Draft', text:'A', hint:''});
      const ta = $('panel-editor-text');
      const writing = $('panel-save-btn').onclick();
      ta.value = 'AB';
      ta.dispatchEvent(new Event('input'));
      release({code:0});
      await writing;
      const retained = editorCtx && editorCtx.original === 'A' && ta.value === 'AB';
      await closeSlideEditor(true);
      appsCache = new Set();
      const writes = [];
      withBusy = async args => {
        writes.push(unb64(args[2]));
        if(writes.length === 1) await new Promise(resolve => { release = resolve; });
        return {code:0};
      };
      const first = togglePkgKey('one','one',true);
      const second = togglePkgKey('two','two',true);
      await new Promise(resolve => setTimeout(resolve, 20));
      const serialized = writes.length === 1;
      release();
      await Promise.all([first,second]);
      withBusy = bridge;
      return {retained,serialized,writes};
    });
    truthy(saved.retained, 'edits made during save remain in the open editor');
    truthy(saved.serialized && saved.writes[1] === 'one\ntwo', 'app changes commit in order');
    await eCtx.close();
  }

  sect('diagnostics cancellation and retry');
  {
    const ctx = await browser.newContext({viewport:{width:360,height:800},reducedMotion:'reduce'});
    await ctx.addInitScript(STUB);
    const page = await ctx.newPage();
    await page.goto(INDEX);
    await page.waitForFunction(() => S.running);
    await page.evaluate(() => {
      navigate('bench');
      selectBenchTab('reachability');
      selectTestTab('web');
      window.pendingChecks = [];
      window.stops = 0;
      window.ctlx = async (args, ms, line) => {
        if(args[0] === 'probe-dpi'){
          line('tool\tcurl');
          return new Promise(resolve => pendingChecks.push({line,resolve}));
        }
        if(args[0] === 'probe-cancel' && ++window.stops === 2) throw Error('cancel failed');
        return {code:0,out:''};
      };
    });
    const button = page.locator('#tb');
    await button.click();
    await page.waitForFunction(() => pendingChecks.length === 1);
    await button.click();
    await page.waitForFunction(() => !testRunning);
    truthy(await button.isEnabled(), 'stop unlocks retry while the original command is still pending');
    await button.click();
    await page.waitForFunction(() => pendingChecks.length === 2);
    await page.evaluate(() => {
      pendingChecks[0].line('H\t9\tstale.invalid');
      pendingChecks[0].resolve({code:130,out:''});
    });
    truthy(await page.evaluate(() => testRunning && !webResults[9] && stops === 1), 'late output and finalization cannot overwrite the next check');
    await page.evaluate(() => navigate('control'));
    await page.waitForFunction(() => !testRunning);
    truthy(await page.evaluate(() => stops === 2 && !$('tb').disabled), 'leaving the page releases the controls even when cancellation fails');
    await page.evaluate(() => {
      pendingChecks[1].resolve({code:130,out:''});
      navigate('bench');
      selectBenchTab('reachability');
      window.ctlx = async args => args[0] === 'get-list' ? {code:0,out:'fallback.invalid'} : {code:1,out:''};
      window.probeFetch = (url, signal) => new Promise(resolve => {
        window.delayedFetch = () => resolve({ok:true,ms:1});
        window.fetchSignal = signal;
      });
      runTest();
    });
    await page.waitForFunction(() => !!window.fetchSignal);
    await page.evaluate(async () => { await stopTest(); delayedFetch(); });
    truthy(await page.evaluate(() => fetchSignal.aborted && !testRunning && !Object.keys(webResults).length), 'cancelled WebView fetch cannot publish a result');
    await ctx.close();
  }

  await require('./lib/material')(browser, INDEX, STUB);
  await browser.close();

  finish();
})();
