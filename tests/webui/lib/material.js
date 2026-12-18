'use strict';
const { sect, truthy, eq } = require('./assert');
const { dispatchSwipe, dispatchTouch } = require('./gestures');

// Run against the same bridge fixture as the existing geometry and swipe tests.
module.exports = async function material(browser, index, stub) {
  const ctx = await browser.newContext({
    viewport: {width: 360, height: 800}, isMobile: true, hasTouch: true, reducedMotion: 'reduce'
  });
  await ctx.addInitScript(stub);
  await ctx.addInitScript(() => localStorage.setItem('m3_no_animations', 'true'));
  const page = await ctx.newPage();
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.setDefaultTimeout(5000);
  const size = (width, height) => page.setViewportSize({width, height});
  const press = key => page.keyboard.press(key);
  const focus = () => page.evaluate(() => document.activeElement.id);
  const go = name => page.evaluate(name => navigate(name), name);

  // The target must own both edges. A pseudo-element under the next row
  // or a parent clipping its child does not provide a usable touch area.
  const touch = (selector, label) => page.locator(selector).evaluateAll(els => {
    return els.length > 0 && els.every(el => {
      el.scrollIntoView({block: 'center', inline: 'nearest'});
      const r = el.getBoundingClientRect();
      if(r.width < 48 || r.height < 48) return false;
      const x = r.x + r.width / 2, y = r.y + r.height / 2;
      return [[0,0],[0,-23],[0,23],[-23,0],[23,0]].every(([dx,dy]) =>
        el.contains(document.elementFromPoint(x+dx,y+dy)));
    });
  }).then(value => truthy(value, label));
  try {
    await page.goto(index);
    await page.waitForFunction(() => S.running && currentStrategy === 'alt13');
    sect('Material layout and navigation');
    for(const w of [320,360,400,467]){
      await size(w, 800);
      truthy(await page.evaluate(() => {
        stopUptTimer();
        $('queue-num').textContent = '65535';
        $('qdrop-num').textContent = '12345678';
        return [99,100,999,1000].every(h => {
          $('upt').textContent = fmtUptime(h * 3600);
          return [...document.querySelectorAll('.hstat-value, .hstat-label')].every(e =>
            e.scrollWidth <= e.clientWidth && e.offsetHeight <= parseFloat(getComputedStyle(e).lineHeight) + 1);
        });
      }), w + 'px: uptime and large counters remain readable without clipping');
    }
    await go('bench');
    for(const w of [599,600,839,840,1024,1280]){
      await size(w, 800);
      const nav = await page.evaluate(() => {
        const bar = $('nav-bar'), r = bar.getBoundingClientRect();
        const active = bar.querySelector('[aria-current="page"]');
        return [getComputedStyle(active).flexDirection, r.height > r.width,
          r.right <= $('scroller').getBoundingClientRect().left,
          active.dataset.page, bar.scrollWidth <= bar.clientWidth &&
          [...bar.querySelectorAll('.nav-label')].every(el => el.scrollWidth <= el.clientWidth)];
      });
      eq(w >= 600 && w < 840 ? 'row' : 'column', nav[0], w + 'px: navigation label orientation');
      eq(w >= 840, nav[1] && nav[2], w + 'px: only expanded windows reserve a rail');
      eq('bench', nav[3], w + 'px: active destination survives resizing');
      truthy(nav[4], w + 'px: every navigation label fits');
    }
    await page.locator('.nav-dest[data-page="config"]').tap();
    eq('config', await page.evaluate(() => currentPage), 'rail selects a page');
    await size(360,800);
    await go('settings');
    await page.evaluate(() => { mdConfirm('Test', 'Test'); });
    eq('d-cancel', await focus(), 'safe initial confirmation focus');
    await press('Escape');
    truthy(await page.evaluate(() => {
      const nav = $('nav-bar');
      nav.querySelector('button').focus();
      return nav.inert && !nav.contains(document.activeElement);
    }), 'dismissing a dialog cannot reactivate off-screen navigation');
    await go('control');
    await page.evaluate(() => $('nav-bar').querySelector('button').focus());
    truthy(await page.evaluate(() => document.activeElement.matches('.nav-dest')), 'top-level navigation becomes focusable again');

    sect('Material sheets and modal focus');
    await page.locator('[onclick*="openStrategySheet"]').first().focus();
    for(const [w,h] of [[568,320],[640,320],[740,360],[844,390],[915,412],[320,568],[320,640],[360,800]]){
      await size(w,h);
      await page.evaluate(() => { closeSheet(); return openStrategySheet(); });
      truthy(await page.evaluate(() => {
        const row = $('strategy-list').querySelector('.selected'), r = row.getBoundingClientRect();
        return row.contains(document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2));
      }), w + '×' + h + ': current preset is in view when the sheet opens');
      truthy(await page.evaluate(() => {
        const btn = $('strategy-apply'), r = btn.getBoundingClientRect();
        const scroll = [$('strategy-list'),$('strat-presets-view'),$('strategy-body')].find(el =>
          getComputedStyle(el).overflowY === 'auto' && el.scrollHeight > el.clientHeight);
        if(!scroll) return false;
        scroll.scrollTop = scroll.scrollHeight;
        const end = $('strategy-list').querySelectorAll('input.radio');
        const last = end[end.length - 1].getBoundingClientRect();
        const canSelect = last.top >= 0 && last.bottom <= document.querySelector('#strategy-sheet .sheet-actions').getBoundingClientRect().top + 1;
        scroll.scrollTop = 0;
        return canSelect && r.bottom <= innerHeight && r.top >= 0 && btn.scrollWidth <= btn.clientWidth &&
          btn.contains(document.elementFromPoint(r.left+r.width/2,r.top+r.height/2));
      }), w + '×' + h + ': last preset and complete Apply action are reachable');
    }
    const drag = page.locator('#strategy-sheet .sheet-drag');
    await page.locator('#strategy-apply').focus();
    await press('Tab');
    truthy(await drag.evaluate(e => e === document.activeElement), 'Tab wraps to the sheet handle');
    await press('Shift+Tab');
    eq('strategy-apply', await focus(), 'Shift+Tab wraps to Apply');
    await size(360,640);
    const top = await page.evaluate(() => $('scroller').scrollTop);
    await press('Tab');
    await press('Tab');
    await press('PageDown');
    truthy(await page.evaluate(y => $('scroller').inert && $('scroller').scrollTop === y &&
      $('strategy-sheet').contains(document.activeElement), top), 'PageDown cannot scroll the underlying page');
    await page.locator('#strat-tab-presets').focus();
    await press('ArrowRight');
    truthy(await page.evaluate(() => $('strat-tab-presets').tabIndex === -1 && $('strat-tab-catalogs').tabIndex === 0 &&
      $('strategy-apply').hidden), 'catalog selection moves the single tab stop and hides Apply');
    await press('ArrowLeft');
    await press('Escape');
    truthy(await page.evaluate(() => document.activeElement.matches('[onclick*="openStrategySheet"]') && !$('scroller').inert),
      'closing the sheet restores the invoking control');

    await go('bench');
    await page.evaluate(() => openBenchSelectSheet());
    for(const [w,h] of [[568,320],[740,360],[320,568]]){
      await size(w,h);
      truthy(await page.evaluate(() => {
        const list = $('bench-select-list'), btn = $('bench-select-apply');
        const items = list.querySelectorAll('input[type="checkbox"]');
        if(!items.length) return false;
        const last = items[items.length-1];
        last.scrollIntoView({block:'end'});
        const row = last.getBoundingClientRect(), action = btn.getBoundingClientRect();
        return list.clientHeight >= 48 && row.top >= 0 && row.bottom <= action.top &&
          action.bottom <= innerHeight && btn.contains(document.elementFromPoint(action.x+24,action.y+24));
      }), w + '×' + h + ': benchmark filters leave room for the selectable list and Apply');
    }
    await size(568,320);
    const filters = page.locator('.bench-filters');
    const [x,y,endY,topBeforeSwipe] = await filters.evaluate(el => {
      el.scrollTop = el.scrollHeight;
      const r = el.getBoundingClientRect();
      return [r.x + r.width / 2, r.top + 16, r.bottom - 8, el.scrollTop];
    });
    const cdp = await ctx.newCDPSession(page);
    await dispatchSwipe(cdp, x, y, x, endY);
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
    truthy(await filters.evaluate((el,top) => openSheetId === 'bench-select-sheet' && el.scrollTop < top,topBeforeSwipe),
      'swiping down in scrolled benchmark filters scrolls back without dismissing the sheet');
    await press('Escape');

    sect('Material labels, tabs, hit targets and import actions');
    await size(360,800);
    await go('apps');
    await touch('#pk-filter-chips .chip:visible', 'each application filter owns a 48px touch area');
    await go('config');
    const menu = page.locator('#impList [aria-haspopup="menu"]');
    await menu.waitFor();
    for(const key of ['Enter','Space','tap']){
      await menu.focus();
      if(key === 'tap') await menu.tap(); else await press(key);
      truthy(await page.evaluate(() => !!openMenuEntry && !editorCtx), key + ': import actions open the menu only');
      await press('Escape');
      truthy(await menu.evaluate(b => b === document.activeElement), 'menu returns focus to trigger');
      truthy(await page.evaluate(() => [...document.querySelectorAll('.menu.closing')].every(m => m.inert)),
        'closing menus cannot intercept the next interaction');
    }
    await page.locator('#impList .import-open').click();
    await page.locator('#editor-panel.open').waitFor();
    await touch('#panel-save-btn', 'editor Save owns a 48px touch area');
    await page.evaluate(() => closeSlideEditor(true));
    await go('bench');
    await touch('#bench-copy-btn', 'copy report owns a 48px touch area');
    for(const [w,h] of [[320,800],[360,800],[400,800],[467,800],[568,320]]){
      await size(w,h);
      truthy(await page.evaluate(() => ['strategies','reachability','domain'].every(tab => {
        selectBenchTab(tab);
        const b = document.querySelector('#bench-subtabs [aria-selected="true"]');
        const r = b.getBoundingClientRect(), bar = $('bench-subtabs').getBoundingClientRect();
        return r.left >= bar.left-1 && r.right <= bar.right+1 &&
          [...$('bench-subtabs').querySelectorAll('button > span:last-child')].every(el => el.scrollWidth <= el.clientWidth);
      })), w + 'px: all testing tabs have readable labels and the selected tab stays visible');
      await page.evaluate(() => { selectBenchTab('strategies'); S.smart=1; runBench(); });
      truthy(await page.evaluate(() => ['d-ok','d-cancel','d-body'].every(id => {
        const e = $(id);
        return e.scrollWidth <= e.clientWidth && e.clientWidth > 0 && e.clientHeight > 0 &&
          e.scrollHeight <= e.clientHeight && e.getBoundingClientRect().bottom <= innerHeight;
      })), w + 'px: Smart dialog actions fit without clipping');
      await press('Escape');
    }
    await page.locator('#bench-tab-strategies').focus();
    await press('ArrowRight');
    eq('bench-tab-reachability', await focus(), 'arrow selects the next tab');
    await press('Tab');
    truthy(await page.evaluate(() => $('test-block').contains(document.activeElement)), 'Tab exits the tablist to its active panel');
    await press('Shift+Tab');
    eq('bench-tab-reachability', await focus(), 'Shift+Tab returns to the selected tab');
    await press('End');
    eq('bench-tab-domain', await focus(), 'End selects the last tab');
    await press('Home');
    eq('bench-tab-strategies', await focus(), 'Home selects the first tab');

    sect('Actionable snackbar lifecycle');
    await page.clock.install();
    await page.evaluate(() => {
      window.invoked = 0;
      $('bench-btn').focus();
      toast('Saved', {label:'Action',fn:()=>window.invoked++});
    });
    await page.clock.fastForward(8500);
    truthy(await page.locator('#prompt-action').isVisible(), 'action remains available after eight seconds');
    await page.locator('#prompt-action').focus();
    await press('Escape');
    eq('bench-btn', await focus(), 'Escape restores focus without navigating');
    truthy(await page.evaluate(() => {
      $('prompt-action').focus();
      $('prompt-action').click();
      return document.activeElement !== $('prompt-action') && !snackAction && !window.invoked;
    }), 'dismissed action cannot receive focus or run');
    await page.evaluate(() => {
      toast('Saved',{fn:()=>window.invoked++});
      $('prompt-close').click();
      $('prompt-action').click();
      toast('Saved',{fn:()=>window.invoked++});
      $('prompt-action').click();
      $('prompt-action').click();
    });
    eq(1, await page.evaluate(() => window.invoked), 'Close discards the callback and activation consumes it once');
    await page.evaluate(() => toast('Done'));
    await page.clock.fastForward(4500);
    truthy(await page.locator('#prompt-container').isHidden(), 'plain notifications expire');
    eq('', errors.join(' | '), 'no browser errors during the Material flows');
  } finally {
    await ctx.close();
  }

  sect('Two-finger zoom and swipe cancellation');
  const phone = await browser.newContext({viewport:{width:360,height:640}, isMobile:true, hasTouch:true});
  try {
    await phone.addInitScript(stub);
    const p = await phone.newPage();
    await p.goto(index);
    await p.waitForFunction(() => S.running);
    const cdp = await phone.newCDPSession(p);
    const touch = (type, xs) => dispatchTouch(cdp, type, xs.map(x => [x,240]));
    await touch('touchStart', [160]);
    await touch('touchMove', [140]);
    await touch('touchStart', [140,220]);
    for(let d=44; d<=116; d+=6) await touch('touchMove', [180-d,180+d]);
    await touch('touchEnd', []);
    await p.waitForFunction(() => visualViewport.scale > 1, null, {timeout:3000});
    truthy(await p.evaluate(() => !swipe.st && currentPage === 'control' && visualViewport.scale > 1),
      'pinching cancels a pending swipe and zooms without switching pages');
  } finally {
    await phone.close();
  }
};
