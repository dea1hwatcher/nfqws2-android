/* nfqws2 WebUI - settings, home Wi-Fi, backup */
// Template switch element ids: id="sw-net-strat" id="animations-toggle"

function settingsRow(o){
  if(o.sw){
    return '<label class="list-item' + (o.sub ? ' two-line' : '') + ' clickable state">' +
      '<span class="li-icon">' + icon(o.icon, 's24') + '</span>' +
      '<span class="li-text"><span class="li-primary">' + esc(t(o.title)) + '</span>' +
        (o.sub ? '<span class="li-secondary">' + esc(o.sub) + '</span>' : '') + '</span>' +
      '<span class="li-trail"><input type="checkbox" class="switch" role="switch" aria-label="' + esc(t(o.title)) + '"' +
        (o.checked ? ' checked' : '') + (o.id ? ' id="' + esc(o.id) + '"' : '') +
        ' onchange="' + o.on + '"></span>' +
    '</label>';
  }
  return '<div class="list-item' + (o.sub ? ' two-line' : '') + (o.on ? ' clickable state' : '') + '"' +
    (o.long ? ' data-long="' + o.long + '"' : '') +
    (o.on ? ' role="button" tabindex="0"' + (o.menu ? ' aria-haspopup="menu"' : '') + ' onclick="' + o.on + '"' : '') + '>' +
    '<span class="li-icon">' + icon(o.icon, 's24') + '</span>' +
    '<span class="li-text"><span class="li-primary">' + esc(t(o.title)) + '</span>' +
      (o.sub ? '<span class="li-secondary">' + esc(o.sub) + '</span>' : '') + '</span>' +
    (o.value ? '<span class="li-trail li-value">' + esc(o.value) + '</span>' : '') +
    (o.chevron ? '<span class="li-trail">' + icon('chevron-right', 's24') + '</span>' : '') +
  '</div>';
}
function renderSettings(force){
  const groups = [
    ['Работа', [
      {icon: 'home', title: 'Домашняя Wi‑Fi', on: "navigate('wifi')", chevron: true},
      {icon: 'refresh', title: 'Стратегии по сетям', sw: true, checked: S.net_strategy == 1, id: 'sw-net-strat', on: 'toggleNetStrategy(this.checked)'}
    ]],
    ['Инструменты', [
      {icon: 'auto', title: 'Умный режим', on: "navigate('smart')", chevron: true},
      {icon: 'apps', title: 'Фильтр приложений', on: "navigate('apps')", chevron: true},
      {icon: 'status', title: 'nfqws2 Helper', sub: t('Плитка быстрых настроек и уведомление о состоянии'), on: 'openHelperApp()', chevron: true},
      {icon: 'medical', title: 'Диагностика', on: "navigate('diag')", chevron: true}
    ]],
    ['Резервная копия', [
      {icon: 'download', title: 'Создать копию', on: 'createBackup()'},
      {icon: 'upload', title: 'Восстановить из копии', on: 'openBackupSheet()'}
    ]],
    ['Оформление', [
      {icon: 'palette', title: 'Тема оформления', on: 'openMonetModal()'},
      {icon: 'motion', title: 'Отключение анимаций', sw: true, checked: isAnimationsDisabled(), id: 'animations-toggle', on: 'toggleAnimations(this.checked)'},
      {icon: 'apps', title: 'Ярлык на рабочий стол', on: 'addDesktopShortcut()'},
      {icon: 'translate', title: 'Язык', value: LANG === 'en' ? 'English' : 'Русский', on: 'pickLanguage(this)', menu: true, long: 'lang'}
    ]],
    ['О модуле', [
      {icon: 'info', title: 'nfqws2 for Android', value: S.version || '—', on: 'openWhatsNew()', chevron: true, long: 'ver'}
    ]]
  ];
  const body = $('settings-body');
  if(!force && body && $('sw-net-strat')){
    const ns = $('sw-net-strat'); if(ns) ns.checked = (S.net_strategy == 1);
    const as = $('animations-toggle'); if(as) as.checked = isAnimationsDisabled();
    return;
  }
  let devHtml = '';
  if(devMode){
    devHtml = '<div class="stack" id="dev-block"><h2 class="subhead">' + esc(t('Для разработчиков')) + '</h2><div class="list" id="dev-sws">' + renderDevRows(S) + '</div></div>';
  }
  setHTML('settings-body', groups.map(([title, rows]) =>
    '<div class="stack"><h2 class="subhead">' + esc(t(title)) + '</h2><div class="list">' + rows.map(settingsRow).join('') + '</div></div>').join('') +
    devHtml, false);
}

/* Settings row long-press: quick actions */
const SETTINGS_LONG = {
  // version — open changelog
  ver: () => openWhatsNew(),
  // language — toggle ru/en directly
  lang: () => {
    setLanguage(LANG === 'en' ? 'ru' : 'en');
    toast(t('Язык переключён: {0}', LANG === 'en' ? 'English' : 'Русский'));
  }
};
if(typeof onLongPress === 'function') onLongPress($('settings-body'), '[data-long]', el => { const f = SETTINGS_LONG[el.dataset.long]; if(f) f(); });
const HELPER_PACKAGE = 'org.nfqws2.helper';
const HELPER_RELEASE_URL = 'https://github.com/duhenduhen/nfqws2-helper/releases/tag/1.0';

let deferredInstallPrompt = null;
if(typeof window !== 'undefined'){
  window.addEventListener('beforeinstallprompt', e => {
    e.preventDefault();
    deferredInstallPrompt = e;
  });
}

function addDesktopShortcut(){
  if(deferredInstallPrompt){
    deferredInstallPrompt.prompt();
    deferredInstallPrompt.userChoice.then(choiceResult => {
      if(choiceResult && choiceResult.outcome === 'accepted'){
        toast(t('Ярлык добавлен на рабочий стол'));
      }
      deferredInstallPrompt = null;
    });
    return;
  }
  mdDialog({
    title: t('Ярлык на рабочий стол'),
    text: t('KernelSU: в списке модулей удерживайте кнопку WebUI на карточке nfqws2 и выберите «Создать ярлык».\nMMRL и KsuWebUI: «Создать ярлык» в меню модуля.\nИконка ярлыка подставится из модуля сама.'),
    iconName: 'apps',
    ok: t('Понятно'),
    cancel: false
  });
}

/* Links open in the system app: navigating inside the WebView loses the module page */
async function openUrl(url){
  const r = await sh('am start -a android.intent.action.VIEW -d ' + q(url) + ' >/dev/null 2>&1', 8000);
  if(r.code) try { window.open(url, '_blank'); } catch(e) {}
}
async function openHelperApp(){
  const installed = await sh('pm path ' + q(HELPER_PACKAGE) + ' >/dev/null 2>&1', 8000);
  if(!installed.code){
    const r = await sh('am start -a android.settings.QS_TILE_SETTINGS >/dev/null 2>&1', 8000);
    if(!r.code) return;
  }
  await openUrl(HELPER_RELEASE_URL);
}
function pickLanguage(anchor){
  openMenu(anchor, [['ru', 'Русский'], ['en', 'English']].map(([k, label]) => ({
    label, icon: k === LANG ? 'check' : '', onClick: () => setLanguage(k)
  })));
}
function setLanguage(l){
  if(l === LANG) return;
  LANG = l;
  store.set('nfq_lang', l);
  rerenderAll();
}
/* Language switch without reload: data-t for static nodes, re-render for the rest */
function rerenderAll(){
  translateStatic();
  renderAppBar(currentPage, false);
  renderStatus(true);
  renderStrategyRow();
  renderMode(); renderListFiles();
  renderLogChips();
  drawThemeUI();
  if(currentPage === 'settings') renderSettings(true);
  if(currentPage === 'smart' && typeof renderSmart === 'function') renderSmart();
  if(typeof renderBenchSelectSummary === 'function') renderBenchSelectSummary();
  if(typeof renderBenchFastToggle === 'function') renderBenchFastToggle();
  if(currentPage === 'apps'){ renderAppModes(); drawPk(false); }
  if(currentPage === 'wifi') renderWifi();
  if(currentPage === 'bench' && typeof testInit === 'function') testInit();
  if(currentPage === 'diag') diagInit();
  if(currentPage === 'logs') loadLog();
  if(currentPage === 'config'){ loadImports(); checkConfModified(); }
}

/* Home Wi-Fi */
let homeList = [], homeLoaded = false, currentSsid = '';
async function wifiInit(){
  renderWifi();
  const [r1, r2] = await Promise.all([ctlx(['get-list', 'home']), ctlx(['wifi-ssid'])]);
  if(r1.code === 0){
    homeLoaded = true;
    homeList = (r1.out || '').split('\n').map(s => s.replace(/\r$/, '')).filter(s => s.trim() && s.trim()[0] !== '#');
  } else {
    homeLoaded = false;
    toast(errText(r1, 'Не удалось загрузить home_wifi.list'));
  }
  currentSsid = r2.code ? '' : r2.out.replace(/\n+$/, '');
  await stat(true);
  renderWifi();
}
function renderWifi(){
  const on = S.home_wifi == 1;
  $('wifi-toggle').checked = on;
  $('wifi-main').classList.toggle('on', on);
  $('wifi-body').classList.toggle('is-disabled', !on);
  $('wifi-body').inert = !on;
  setHTML('wifi-suggest', on && currentSsid && !homeList.includes(currentSsid)
    ? '<div class="suggest">' + icon('wifi', 's24') +
        '<span class="grow">' + esc(t('Сейчас телефон подключён к «{0}». Добавить эту сеть в домашние?', currentSsid)) + '</span>' +
        '<button class="btn tonal sm state" onclick="addHome(' + jsArg(currentSsid) + ')">' + esc(t('Добавить')) + '</button></div>'
    : '', true);
  setHTML('wifi-list', homeList.length ? homeList.map(s =>
    '<div class="list-item">' +
      '<span class="li-icon plain">' + icon('wifi', 's24') + '</span>' +
      '<span class="li-text"><span class="li-primary truncate">' + esc(s) + '</span>' +
        (s === currentSsid ? '<span class="li-secondary">' + esc(t('Подключено сейчас')) + '</span>' : '') + '</span>' +
      '<button class="icon-btn sm state" aria-label="' + esc(t('Убрать сеть {0}', s)) + '" onclick="removeHome(' + jsArg(s) + ')">' +
        icon('trash', 's20') + '</button>' +
    '</div>').join('')
    : '<div class="empty"><span class="empty-icon">' + icon('home', 's24') + '</span><span>' +
      esc(t('Домашних сетей пока нет. Подключитесь к своей Wi‑Fi — модуль сам предложит её добавить.')) + '</span></div>', false);
}
async function saveHomeList(list){
  if(!homeLoaded){
    toast(t('Список домашних сетей ещё не загружен'));
    return false;
  }
  const r = await withBusy(['save-list-b64', 'home', b64(list.join('\n') + (list.length ? '\n' : ''))], 30000);
  if(r.code){ toast(errText(r, 'Не удалось сохранить')); return false; }
  homeList = list;
  return true;
}
async function addHome(ssid){
  ssid = String(ssid || '');
  if(!ssid || homeList.includes(ssid)) return;
  if(await saveHomeList(homeList.concat([ssid]))){
    toast(t('«{0}» добавлена в домашние сети', ssid));
    await stat(true);
    renderWifi();
  }
}
async function removeHome(ssid){
  if(await saveHomeList(homeList.filter(s => s !== ssid))){
    toast(t('«{0}» убрана из домашних сетей', ssid));
    await stat(true);
    renderWifi();
  }
}
async function addHomeManual(){
  const v = await mdPrompt(t('Добавить сеть'), t('Имя сети (SSID) в точности как в настройках Wi‑Fi.'), currentSsid && !homeList.includes(currentSsid) ? currentSsid : '', 'SSID',
    {ok: t('Добавить')});
  if(v) addHome(v);
}
async function setHomeWifi(on){
  const r = await withBusy(['set', 'HOME_WIFI', on ? '1' : '0'], 40000);
  if(r.code){ toast(errText(r, 'Не удалось сохранить')); $('wifi-toggle').checked = !on; return; }
  await stat(true);
  renderWifi();
  // Offer the current network right after the feature is turned on
  if(on && currentSsid && !homeList.includes(currentSsid)){
    const ok = await mdConfirm(t('Это домашняя сеть?'),
      t('Сейчас телефон подключён к «{0}». Добавить её в домашние — тогда в ней обход будет вставать на паузу.', currentSsid),
      {ok: t('Добавить'), cancel: t('Не сейчас'), iconName: 'home'});
    if(ok) addHome(currentSsid);
  }
}

/* Backup */
const UI_KEYS = ['m3_seed', 'm3_mode', 'm3_amoled', 'm3_monochrome', 'm3_no_animations', 'm3_animations', 'nfq_lang', 'nfq_dev', 'nfq_bench_strats', 'nfq_bench_fast'];
async function createBackup(){
  const targetDir = await promptSaveDir('Сохранить копию');
  if(!targetDir) return;
  const ui = {};
  UI_KEYS.forEach(k => { const v = store.get(k); if(v != null) ui[k] = v; });
  const r = await withBusy(window.ksu ? ['backup-create', b64(JSON.stringify(ui)), targetDir] : ['backup-create', b64(JSON.stringify(ui))], 60000);
  if(r.code){ toast(errText(r, 'Не удалось создать копию')); return; }
  const parts = r.out.trim().split('\n')[0].split('\t');
  const filename = parts[0] || ('nfqws2-backup-' + Date.now() + '.tar');
  const filePath = parts[1] || '';
  const b64Data = parts[2] || '';
  if(b64Data){
    const blob = b64toBlob(b64Data, 'application/x-tar');
    await exportBlobFile(blob, filename, 'application/x-tar', filePath, targetDir);
  } else {
    toast(t('Копия сохранена: {0}', filename));
  }
}
async function openBackupSheet(){
  setHTML('backup-list', '<div class="list-item"><span class="spinner"></span><span class="li-text"><span class="li-secondary">' +
    esc(t('Поиск копий…')) + '</span></span></div>', false);
  openSheet('backup-sheet');
  const r = await ctlx(['backup-list']);
  const rows = (r.code ? '' : r.out).split('\n').filter(Boolean).map(l => l.split('\t'));
  setHTML('backup-list', rows.length ? rows.map(([name, size]) => {
    const m = name.match(/(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})/);
    const when = m ? m[3] + '.' + m[2] + '.' + m[1] + ' ' + m[4] + ':' + m[5] : name;
    return '<div class="list-item two-line clickable state" role="button" tabindex="0" onclick="restoreBackup(' + jsArg(name) + ')">' +
      '<span class="li-icon">' + icon('upload', 's24') + '</span>' +
      '<span class="li-text"><span class="li-primary">' + esc(when) + '</span>' +
        '<span class="li-secondary li-mono truncate">' + esc(name) + ' · ' + Math.max(1, Math.round((+size || 0) / 1024)) + ' KB</span></span>' +
    '</div>';
  }).join('') : '<div class="empty"><span class="empty-icon">' + icon('download', 's24') + '</span><span>' +
    esc(t('В памяти устройства нет копий nfqws2-backup-*.tar. Выберите файл вручную.')) + '</span></div>');
}
function applyRestoredUi(raw){
  const line = (raw || '').trim().split('\n')[0];
  if(line){
    try {
      const ui = JSON.parse(unb64(line));
      UI_KEYS.forEach(k => { if(ui[k] != null) store.set(k, String(ui[k])); });
      LANG = store.get('nfq_lang') === 'en' ? 'en' : 'ru';
      devMode = store.get('nfq_dev') !== '0';
      currentMode = store.get('m3_mode') || 'auto';
      const sd = (store.get('m3_seed') || '').toLowerCase();
      if(/^#[0-9a-f]{6}$/.test(sd)) currentSeed = sd;
      applyTheme();
    } catch(e) {}
  }
  stat();
  initStrategySelector();
  if(typeof loadBenchSelection === 'function') loadBenchSelection();
  if(typeof renderBenchSelectSummary === 'function') renderBenchSelectSummary();
  if(typeof renderBenchFastToggle === 'function') renderBenchFastToggle();
  rerenderAll();
}
async function restoreBackupFromFile(file){
  if(!file) return;
  if($('backupFile')) $('backupFile').value = '';
  if(!await mdConfirm(t('Восстановить копию?'),
    t('Конфиг, пользовательские списки, стратегии и оформление будут заменены содержимым «{0}».', file.name),
    {ok: t('Восстановить'), danger: true})) return;
  closeSheet();
  try {
    const b64Data = await blobToB64(file);
    const r = await withBusy(['backup-restore-b64', b64Data], 90000);
    if(r.code){ toast(errText(r, 'Не удалось восстановить копию')); return; }
    applyRestoredUi(r.out);
    toast(t('Копия восстановлена'));
  } catch(e){
    toast(t('Ошибка чтения файла: {0}', (e && e.message) || String(e)));
  }
}
async function restoreBackup(name){
  if(!await mdConfirm(t('Восстановить копию?'), t('Конфиг, пользовательские списки, стратегии и оформление будут заменены содержимым «{0}».', name),
    {ok: t('Восстановить'), danger: true})) return;
  closeSheet();
  const r = await withBusy(['backup-restore', name], 90000);
  if(r.code){ toast(errText(r, 'Не удалось восстановить копию')); return; }
  applyRestoredUi(r.out);
  toast(t('Копия восстановлена'));
}

async function toggleNetStrategy(checked){
  const on = typeof checked === 'boolean' ? checked : (S.net_strategy != 1);
  const r = await withBusy(['set', 'NET_STRATEGY', on ? '1' : '0'], 40000);
  if(r.code){
    toast(errText(r, 'Не удалось переключить привязку стратегий'));
    const sw = $('sw-net-strat');
    if(sw) sw.checked = (S.net_strategy == 1);
  } else {
    S.net_strategy = on ? 1 : 0;
    stat();
  }
}

/* Strategy Testing (Benchmark) */
let benchRunning = false;
let benchCancelled = false;
let benchSlotsLabel = '';
let benchResults = {};
let benchTotalStrats = 0;
let benchBestStrat = null;
let benchSelected = null;
let benchFast = true;
let pendingBenchSet = new Set();
let benchSelectQuery = '';

function isBenchFast(){
  if(typeof store === 'undefined') return benchFast;
  return store.get('nfq_bench_fast') !== '0';
}
function renderBenchFastToggle(){
  benchFast = isBenchFast();
  const el = $('bench-fast-toggle');
  if(el) el.checked = benchFast;
}
function setBenchFast(on){
  benchFast = !!on;
  if(typeof store !== 'undefined'){
    if(benchFast) store.del('nfq_bench_fast');
    else store.set('nfq_bench_fast', '0');
  }
}

function loadBenchSelection(){
  if(typeof store === 'undefined'){ benchSelected = null; return; }
  const raw = store.get('nfq_bench_strats');
  if(!raw){ benchSelected = null; return; }
  try {
    const arr = JSON.parse(raw);
    benchSelected = Array.isArray(arr) && arr.length
      ? [...new Set(arr.filter(x => typeof x === 'string' && x.trim()))]
      : null;
  } catch(e){
    benchSelected = null;
  }
}
loadBenchSelection();
if(typeof document !== 'undefined'){ renderBenchFastToggle(); renderBenchSelectSummary(); }

function getAvailableBenchNames(){
  return (typeof strategies !== 'undefined' && Array.isArray(strategies) && strategies.length)
    ? strategies.map(s => s.name)
    : [];
}

function getEffectiveBenchStrategies(){
  const avail = getAvailableBenchNames();
  if(!benchSelected || !benchSelected.length) return null;
  if(avail.length <= 1) return benchSelected.slice();
  const chosen = avail.filter(n => benchSelected.includes(n));
  if(!chosen.length){
    if(avail.length > 1) saveBenchSelection(null);
    return null;
  }
  if(chosen.length === avail.length && avail.length > 1){
    saveBenchSelection(null);
    return null;
  }
  return chosen;
}

function saveBenchSelection(list){
  benchSelected = list && list.length ? [...new Set(list)] : null;
  if(typeof store !== 'undefined'){
    if(benchSelected) store.set('nfq_bench_strats', JSON.stringify(benchSelected));
    else store.del('nfq_bench_strats');
  }
}

function renderBenchSelectSummary(){
  const el = $('bench-select-summary');
  if(!el) return;
  const avail = getAvailableBenchNames();
  const eff = getEffectiveBenchStrategies();
  const sName = n => typeof strategyName === 'function' ? strategyName(n) : n;
  if(!eff){
    el.textContent = avail.length > 1 ? t('Все доступные ({0})', avail.length) : t('Все доступные');
    return;
  }
  if(eff.length <= 3){
    el.textContent = t('Выбрано {0}: {1}', eff.length, eff.map(sName).join(', '));
  } else {
    el.textContent = t('Выбрано {0} из {1}', eff.length, Math.max(avail.length, eff.length));
  }
}

async function initBenchSelector(){
  loadBenchSelection();
  renderBenchFastToggle();
  renderBenchSelectSummary();
  if(getAvailableBenchNames().length <= 1 && typeof loadStrategies === 'function'){
    await loadStrategies();
    renderBenchSelectSummary();
  }
}

function updateBenchSelectMeta(){
  const total = getAvailableBenchNames().length;
  const cnt = pendingBenchSet.size;
  const cntEl = $('bench-select-count');
  if(cntEl){
    cntEl.textContent = cnt > 0 ? t('Выбрано: {0} из {1}', cnt, total || cnt) : t('Выберите хотя бы одну стратегию');
    cntEl.classList.toggle('bad', cnt === 0);
  }
  const applyBtn = $('bench-select-apply');
  if(applyBtn) applyBtn.disabled = cnt === 0;
}

function renderBenchSelectList(){
  const box = $('bench-select-list');
  if(!box) return;
  const list = (typeof strategies !== 'undefined' && Array.isArray(strategies))
    ? strategies
    : [{ name: 'default', kind: 'builtin', mod: false }];
  const groups = typeof STRATEGY_GROUPS !== 'undefined' ? STRATEGY_GROUPS : [['base', 'Базовая']];
  const gFn = typeof strategyGroup === 'function' ? strategyGroup : (() => 'base');
  const gTitleFn = typeof groupTitle === 'function' ? groupTitle : (() => t('Базовая'));
  const sNameFn = typeof strategyName === 'function' ? strategyName : (n => n);
  const curStrat = typeof currentStrategy !== 'undefined' ? currentStrategy : 'default';
  const qStr = (benchSelectQuery || '').trim().toLowerCase();
  const cmp = (a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' });

  const parts = [];
  groups.forEach(([g]) => {
    const gt = gTitleFn(g);
    const items = list.filter(s => gFn(s) === g && (!qStr ||
      s.name.toLowerCase().includes(qStr) ||
      sNameFn(s.name).toLowerCase().includes(qStr) ||
      gt.toLowerCase().includes(qStr)
    )).sort(cmp);
    if(!items.length) return;
    const allInGroupSel = items.every(s => pendingBenchSet.has(s.name));
    const selCount = items.filter(s => pendingBenchSet.has(s.name)).length;
    parts.push(
      '<div class="sheet-group sheet-group-row" role="presentation">' +
        '<span>' + esc(gt) + ' <span class="muted t-label-medium" data-bsgc="' + esc(g) + '">(' + selCount + '/' + items.length + ')</span></span>' +
        '<button type="button" class="btn text sm state" data-bsg="' + esc(g) + '">' +
          esc(allInGroupSel ? t('Снять') : t('Выбрать')) +
        '</button>' +
      '</div>' +
      '<div class="list">' + items.map(s => {
        const sel = pendingBenchSet.has(s.name);
        const tags = (s.mod || s.kind === 'import' || s.name === curStrat)
          ? '<span class="li-tags">' +
              (s.name === curStrat ? '<span class="pill">' + esc(t('Текущая')) + '</span>' : '') +
              (s.mod ? '<span class="pill tonal">' + esc(t('Изменена')) + '</span>' : '') +
              (s.kind === 'import' ? '<span class="pill tonal">' + esc(t('Импорт')) + '</span>' : '') +
            '</span>'
          : '';
        return '<label class="list-item clickable state' + (sel ? ' selected' : '') + '" data-bsgrp="' + esc(g) + '">' +
          '<input type="checkbox" class="checkbox" data-bs="' + esc(s.name) + '"' + (sel ? ' checked' : '') + '>' +
          '<span class="li-text"><span class="li-primary truncate">' + esc(sNameFn(s.name)) + '</span>' + tags + '</span>' +
        '</label>';
      }).join('') + '</div>'
    );
  });

  box.innerHTML = parts.length
    ? parts.join('')
    : '<div class="empty"><span class="empty-title">' + esc(t('Ничего не найдено')) + '</span></div>';

  box.querySelectorAll('input[data-bs]').forEach(cb => {
    cb.onchange = () => {
      const name = cb.getAttribute('data-bs');
      if(cb.checked) pendingBenchSet.add(name);
      else pendingBenchSet.delete(name);
      const row = cb.closest('.list-item');
      if(row){
        row.classList.toggle('selected', cb.checked);
        const grp = row.getAttribute('data-bsgrp');
        const grpRows = grp ? [...box.querySelectorAll('.list-item[data-bsgrp]')]
          .filter(el => el.getAttribute('data-bsgrp') === grp) : [];
        const gBtn = grp ? [...box.querySelectorAll('button[data-bsg]')]
          .find(el => el.getAttribute('data-bsg') === grp) : null;
        const gCnt = grp ? [...box.querySelectorAll('[data-bsgc]')]
          .find(el => el.getAttribute('data-bsgc') === grp) : null;
        const selN = grpRows.filter(el => {
          const inp = el.querySelector('input[data-bs]');
          return inp && inp.checked;
        }).length;
        if(gCnt) gCnt.textContent = '(' + selN + '/' + grpRows.length + ')';
        if(gBtn) gBtn.textContent = selN === grpRows.length ? t('Снять') : t('Выбрать');
      }
      updateBenchSelectMeta();
    };
  });
  box.querySelectorAll('button[data-bsg]').forEach(b => {
    b.onclick = () => toggleBenchGroup(b.getAttribute('data-bsg'));
  });
}

function getVisibleBenchItems(){
  const list = (typeof strategies !== 'undefined' && Array.isArray(strategies))
    ? strategies
    : [{ name: 'default', kind: 'builtin', mod: false }];
  const qStr = (benchSelectQuery || '').trim().toLowerCase();
  if(!qStr) return list;
  const gFn = typeof strategyGroup === 'function' ? strategyGroup : (() => 'base');
  const gTitleFn = typeof groupTitle === 'function' ? groupTitle : (() => '');
  const sNameFn = typeof strategyName === 'function' ? strategyName : (n => n);
  return list.filter(s =>
    s.name.toLowerCase().includes(qStr) ||
    sNameFn(s.name).toLowerCase().includes(qStr) ||
    gTitleFn(gFn(s)).toLowerCase().includes(qStr)
  );
}

function toggleBenchGroup(grp){
  const qStr = (benchSelectQuery || '').trim().toLowerCase();
  const gFn = typeof strategyGroup === 'function' ? strategyGroup : (() => 'base');
  const gTitleFn = typeof groupTitle === 'function' ? groupTitle : (() => '');
  const sNameFn = typeof strategyName === 'function' ? strategyName : (n => n);
  const items = getAvailableBenchNames().length && Array.isArray(strategies)
    ? strategies.filter(s => gFn(s) === grp && (!qStr ||
        s.name.toLowerCase().includes(qStr) ||
        sNameFn(s.name).toLowerCase().includes(qStr) ||
        gTitleFn(gFn(s)).toLowerCase().includes(qStr)))
    : [];
  if(!items.length) return;
  const allSel = items.every(s => pendingBenchSet.has(s.name));
  items.forEach(s => {
    if(allSel) pendingBenchSet.delete(s.name);
    else pendingBenchSet.add(s.name);
  });
  const box = $('bench-select-list');
  const top = box ? box.scrollTop : 0;
  renderBenchSelectList();
  if(box) box.scrollTop = top;
  updateBenchSelectMeta();
}

function benchSelectAll(select){
  const items = getVisibleBenchItems();
  items.forEach(s => {
    if(select) pendingBenchSet.add(s.name);
    else pendingBenchSet.delete(s.name);
  });
  const box = $('bench-select-list');
  const top = box ? box.scrollTop : 0;
  renderBenchSelectList();
  if(box) box.scrollTop = top;
  updateBenchSelectMeta();
}

function benchSelectCurrent(){
  const cur = (typeof currentStrategy !== 'undefined' && currentStrategy) ? currentStrategy : 'default';
  pendingBenchSet = new Set([cur]);
  const box = $('bench-select-list');
  const top = box ? box.scrollTop : 0;
  renderBenchSelectList();
  if(box) box.scrollTop = top;
  updateBenchSelectMeta();
}

function onBenchSelectSearchInput(val){
  benchSelectQuery = String(val || '');
  const clr = $('bench-select-search-clear');
  if(clr) clr.hidden = !benchSelectQuery;
  renderBenchSelectList();
}

function clearBenchSelectSearch(){
  benchSelectQuery = '';
  const inp = $('bench-select-search');
  if(inp){ inp.value = ''; try { inp.focus(); } catch(e) {} }
  const clr = $('bench-select-search-clear');
  if(clr) clr.hidden = true;
  renderBenchSelectList();
}

async function openBenchSelectSheet(){
  if(benchRunning){
    toast(t('Сначала остановите текущее тестирование'));
    return;
  }
  loadBenchSelection();
  benchSelectQuery = '';
  const inp = $('bench-select-search');
  if(inp) inp.value = '';
  const clr = $('bench-select-search-clear');
  if(clr) clr.hidden = true;
  const eff = getEffectiveBenchStrategies();
  pendingBenchSet = new Set(eff || getAvailableBenchNames());
  renderBenchSelectList();
  updateBenchSelectMeta();
  if(typeof openSheet === 'function') openSheet('bench-select-sheet');
  if(typeof loadStrategies === 'function'){
    const hadNone = getAvailableBenchNames().length <= 1;
    await loadStrategies();
    if(typeof openSheetId !== 'undefined' && openSheetId === 'bench-select-sheet'){
      const avail = getAvailableBenchNames();
      if(eff === null || hadNone){
        const curEff = getEffectiveBenchStrategies();
        pendingBenchSet = new Set(curEff || avail);
      } else {
        const availSet = new Set(avail);
        pendingBenchSet = new Set([...pendingBenchSet].filter(n => availSet.has(n)));
      }
      const box = $('bench-select-list');
      const top = box ? box.scrollTop : 0;
      renderBenchSelectList();
      if(box) box.scrollTop = top;
      updateBenchSelectMeta();
    }
  }
}

function applyBenchSelect(){
  if(!pendingBenchSet.size) return;
  const avail = getAvailableBenchNames();
  const chosen = avail.length ? avail.filter(n => pendingBenchSet.has(n)) : [...pendingBenchSet];
  if(!chosen.length) return;
  if(avail.length > 1 && chosen.length === avail.length){
    saveBenchSelection(null);
  } else {
    saveBenchSelection(chosen);
  }
  if(typeof closeSheet === 'function') closeSheet();
  renderBenchSelectSummary();
}

function updateBenchButtons(running){
  ['bench-select-row', 'bench-fast-row'].forEach(id => {
    const row = $(id);
    if(row){
      row.classList.toggle('is-disabled', !!running);
      row.setAttribute('aria-disabled', running ? 'true' : 'false');
    }
  });
  const ft = $('bench-fast-toggle');
  if(ft) ft.disabled = !!running;
  const el = $('bench-btn');
  if(!el) return;
  el.disabled = false;
  if(running){
    el.classList.add('danger');
    el.innerHTML = icon('stop', 's18') + '<span>' + esc(t('Остановить')) + '</span>';
  } else {
    el.classList.remove('danger');
    el.innerHTML = icon('play', 's18') + '<span>' + esc(t('Запустить тестирование')) + '</span>';
  }
}

function updateBenchButtonsStopping(){
  ['bench-select-row', 'bench-fast-row'].forEach(id => {
    const row = $(id);
    if(row){
      row.classList.add('is-disabled');
      row.setAttribute('aria-disabled', 'true');
    }
  });
  const ft = $('bench-fast-toggle');
  if(ft) ft.disabled = true;
  const el = $('bench-btn');
  if(!el) return;
  el.disabled = true;
  el.innerHTML = '<span class="spinner"></span><span>' + esc(t('Остановка…')) + '</span>';
}

function renderBenchRow(idx, name, ok, total, avg_ms, top_fail, isRunning, yt_ok, dc_ok, broken){
  const stratTitle = typeof strategyName === 'function' ? strategyName(name) : name;
  if(isRunning){
    return '<div class="list-item two-line" id="benchrow' + idx + '">' +
      '<span class="status info"><span class="spinner sm"></span></span>' +
      '<span class="li-text">' +
        '<span class="li-primary truncate">' + esc(stratTitle) + ' <span class="muted li-mono">(' + esc(name) + ')</span></span>' +
        '<span class="li-secondary">' + esc(t('Тестирование соединений…')) + '</span>' +
      '</span>' +
      '<span class="li-trail li-value">…</span>' +
    '</div>';
  }
  const isAllOk = total > 0 && ok === total;
  const isPartOk = ok > 0;
  const stClass = isAllOk ? 'ok' : (isPartOk ? 'warn' : 'bad');
  const icName = isAllOk ? 'check' : (isPartOk ? 'warn' : 'close');
  let sub = '';
  if(total === 0){
    sub = t('Не запустилась');
  } else {
    sub = t('Успешно: {0}/{1}', ok, total);
    if(ok > 0) sub += ` · ${avg_ms} ` + t('мс');
    if(top_fail && top_fail !== '-'){
      const reasonsDict = typeof PROBE_REASON !== 'undefined' ? PROBE_REASON : {};
      const failReason = t(reasonsDict[top_fail] || top_fail);
      sub += ` · ${failReason}`;
    }
    if(broken && broken > 0){
      sub += ' · ' + t('ломает {0}', broken);
    }
  }

  let svcBadges = '';
  if(total > 0 && (yt_ok !== undefined || dc_ok !== undefined)){
    const ytPill = yt_ok > 0
      ? '<span class="pill compact ok">YT ✓</span>'
      : '<span class="pill compact tonal">YT ✗</span>';
    const dcPill = dc_ok > 0
      ? '<span class="pill compact ok">DC ✓</span>'
      : '<span class="pill compact tonal">DC ✗</span>';
    svcBadges = ' <span class="badge-row">' + ytPill + dcPill + '</span>';
  }
  let regrBadge = '';
  if(broken && broken > 0){
    regrBadge = ' <span class="pill compact bad" title="' + esc(t('Ломает ранее работавшие сайты')) + '">' + esc(t('Регрессия -{0}', broken)) + '</span>';
  }

  const pct = total > 0 ? Math.round((ok / total) * 100) + '%' : '0%';
  return '<div class="list-item two-line" id="benchrow' + idx + '">' +
    '<span class="status ' + stClass + '">' + icon(icName, 's16') + '</span>' +
    '<span class="li-text">' +
      '<span class="li-primary truncate">' + esc(stratTitle) + ' <span class="muted li-mono">(' + esc(name) + ')</span>' + svcBadges + regrBadge + '</span>' +
      '<span class="li-secondary">' + esc(sub) + '</span>' +
    '</span>' +
    '<span class="li-trail ' + (isAllOk || isPartOk ? 'li-value' : 't-label-medium bad') + '">' + esc(pct) + '</span>' +
  '</div>';
}

function renderBenchBest(name, ok, total, avg_ms, best_yt, best_dc){
  const el = $('bench-best');
  if(!el) return;
  if(!name || ok <= 0){
    el.hidden = false;
    el.innerHTML = banner('danger', 'error', t('Ни одна стратегия не сработала') + ': ' +
      t('Все протестированные стратегии потерпели неудачу на контрольном наборе сайтов.'));
    return;
  }
  el.hidden = false;
  const stratTitle = typeof strategyName === 'function' ? strategyName(name) : name;
  const cur = (typeof currentStrategy !== 'undefined' && currentStrategy) ? currentStrategy : 'default';
  const isCurrent = cur === name;

  const countBadge = t('{0}/{1} хостов ({2} мс)', ok, total, avg_ms);
  const descText = t('Стратегия «{0}» показала максимальную проходимость и скорость на контрольных ресурсах.', stratTitle);

  let extraButtons = '';
  if(best_yt && best_yt !== '-' && best_yt !== name){
    const ytTitle = typeof strategyName === 'function' ? strategyName(best_yt) : best_yt;
    const isYtCurrent = cur === best_yt;
    extraButtons += '<button class="btn with-icon state ' + (isYtCurrent ? 'tonal' : '') + '" onclick="applyBenchStrategy(' + jsArg(best_yt) + ')"' + (isYtCurrent ? ' disabled' : '') + '>' +
      icon(isYtCurrent ? 'check' : 'tune', 's18') +
      '<span>' + (isYtCurrent ? esc(t('YouTube: «{0}» активна', ytTitle)) : esc(t('YouTube Focus: «{0}»', ytTitle))) + '</span>' +
    '</button>';
  }
  if(best_dc && best_dc !== '-' && best_dc !== name && best_dc !== best_yt){
    const dcTitle = typeof strategyName === 'function' ? strategyName(best_dc) : best_dc;
    const isDcCurrent = cur === best_dc;
    extraButtons += '<button class="btn with-icon state ' + (isDcCurrent ? 'tonal' : '') + '" onclick="applyBenchStrategy(' + jsArg(best_dc) + ')"' + (isDcCurrent ? ' disabled' : '') + '>' +
      icon(isDcCurrent ? 'check' : 'tune', 's18') +
      '<span>' + (isDcCurrent ? esc(t('Discord: «{0}» активна', dcTitle)) : esc(t('Discord Focus: «{0}»', dcTitle))) + '</span>' +
    '</button>';
  }

  el.innerHTML = '<div class="subhead-row mt-0">' +
    '<span class="subhead plain">' + esc(t('Лучшая стратегия по результатам прохода')) + '</span>' +
    '<span class="badge number tonal">' + esc(countBadge) + '</span>' +
  '</div>' +
  '<div class="t-body-medium">' +
    esc(descText) +
  '</div>' +
  '<div class="row wrap gap-sm mt-md">' +
    '<button class="btn with-icon state ' + (isCurrent ? 'tonal' : '') + '" onclick="applyBenchStrategy(' + jsArg(name) + ')"' + (isCurrent ? ' disabled' : '') + '>' +
      icon(isCurrent ? 'check' : 'tune', 's18') +
      '<span>' + (isCurrent ? esc(t('Стратегия «{0}» уже действует', stratTitle)) : esc(t('Применить «{0}»', stratTitle))) + '</span>' +
    '</button>' +
    extraButtons +
  '</div>';
}

function wilsonScore(ok, total) {
  if (!total || total <= 0) return 0;
  const z = 1.96;
  const n = total;
  const p = ok / n;
  const z2 = z * z;
  return (p + z2 / (2 * n) - z * Math.sqrt((p * (1 - p) + z2 / (4 * n)) / n)) / (1 + z2 / n);
}

function sortBenchList(){
  const listEl = $('bench-list');
  if(!listEl) return;
  const sorted = Object.values(benchResults).sort((a, b) => {
    const sA = wilsonScore(Math.max(0, a.ok - (a.broken || 0) * 3), a.total);
    const sB = wilsonScore(Math.max(0, b.ok - (b.broken || 0) * 3), b.total);
    return (sB - sA) || (b.ok - a.ok) || (a.avg_ms - b.avg_ms);
  });
  listEl.innerHTML = sorted.map(it => renderBenchRow(it.idx, it.name, it.ok, it.total, it.avg_ms, it.top_fail, false, it.yt_ok, it.dc_ok, it.broken)).join('');
}

function resetBenchResults(){
  const listEl = $('bench-list');
  if(listEl){ listEl.innerHTML = ''; listEl._html = ''; }
  benchResults = {};
  benchTotalStrats = 0;
  benchBestStrat = null;
  const badge = $('bench-badge');
  if(badge){ badge.hidden = true; badge.textContent = ''; }
  const best = $('bench-best');
  if(best){ best.hidden = true; best.innerHTML = ''; }
  const warnEl = $('bench-warn');
  if(warnEl){ warnEl.hidden = true; warnEl.innerHTML = ''; }
}

let benchRunToken = 0;

async function stopBench(){
  if(!benchRunning) return;
  benchCancelled = true;
  updateBenchButtonsStopping();
  await ctlx(['probe-cancel']);
  toast(t('Проверка остановлена'));
}

async function runBench(){
  if(benchRunning){
    await stopBench();
    return;
  }

  if(typeof isSmartMode === 'function' && isSmartMode()){
    const opt = await mdDialog({
      title: t('Тестирование в умном режиме'),
      text: t('Включён умный режим. Перейти в Умный режим для калибровки вариантов без перезапуска службы?'),
      ok: t('В умный режим'),
      cancel: t('Тестировать монолитные')
    });
    if(opt == null) return;
    if(opt === true){
      if(typeof navigate === 'function') navigate('smart');
      setTimeout(() => {
        const sb = $('smart-bench-box');
        if(sb) sb.scrollIntoView({ behavior: 'smooth' });
      }, 150);
      return;
    }
  }

  const runToken = ++benchRunToken;
  benchRunning = true;
  benchCancelled = false;
  benchSlotsLabel = '';
  resetBenchResults();

  updateBenchButtons(true);

  let gotBest = false, quic = null;
  const onLine = l => {
    if(benchCancelled || runToken !== benchRunToken) return;
    const p = l.split('\t');
    if(p[0] === 'BENCH_MODE') {
      // Bench reports concurrent slot count to display in badge
      benchSlotsLabel = (p[1] === 'parallel' && (+p[2] || 0) > 1) ? ' · ' + t('Параллельно: {0}', +p[2]) : '';
    } else if(p[0] === 'BENCH_WARN') {
      const code = p[1] || '';
      const msg = code === 'whitelist'
        ? t('Канал ограничен белым списком оператора: зарубежные узлы недоступны даже по HTTP')
        : code === 'wave'
          ? t('Возможна волна блокировок или деградация зарубежного канала на стороне провайдера')
          : code === 'round_contaminated'
            ? t('Стороннее изменение правил брандмауэра исказило раунд тестирования')
            : code === 'gw_unprimed'
              ? t('Лидер «{0}» использует большой seqovl без прайма tcp_ts и может рвать Discord Gateway', p[2] || '')
              : '';
      if(msg){
        const bw = $('bench-warn');
        if(bw){
          if(!String(bw.innerHTML || '').includes(esc(msg))){
            bw.innerHTML += banner('', 'warn', msg);
          }
          bw.hidden = false;
        }
        toast(msg);
      }
    } else if(p[0] === 'BENCH_START') {
      benchTotalStrats = +p[1] || 0;
      if(typeof setProgress === 'function') setProgress(2);
      const badge = $('bench-badge');
      if(badge){
        badge.hidden = false;
        badge.className = 'pill tonal';
        badge.textContent = t('Проверка 0/{0}', benchTotalStrats);
      }
    } else if(p[0] === 'BENCH_RUN') {
      const idx = p[1], strat = p[2], total = p[3];
      if(typeof setProgress === 'function' && (+total || 0) > 0) setProgress(5 + ((+idx) / (+total)) * 85);
      const badge = $('bench-badge');
      if(badge){
        badge.hidden = false;
        badge.className = 'pill tonal';
        badge.textContent = t('Тест {0}/{1}: {2}', +idx + 1, total, typeof strategyName === 'function' ? strategyName(strat) : strat) + benchSlotsLabel;
      }
      const existing = $('benchrow' + idx);
      const rowHtml = renderBenchRow(idx, strat, null, null, null, null, true);
      if(existing) existing.outerHTML = rowHtml;
      else if($('bench-list')) $('bench-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'BENCH_RES') {
      const idx = p[1], strat = p[2], ok = +p[3] || 0, total = +p[4] || 0, avg_ms = +p[5] || 0, top_fail = p[6] || '-';
      const yt_ok = p[7] !== undefined ? +p[7] : undefined;
      const dc_ok = p[8] !== undefined ? +p[8] : undefined;
      // A new measurement supersedes the earlier regression verdict.
      const broken = 0;
      benchResults[strat] = { idx, name: strat, ok, total, avg_ms, top_fail, yt_ok, dc_ok, broken };
      const existing = $('benchrow' + idx);
      const rowHtml = renderBenchRow(idx, strat, ok, total, avg_ms, top_fail, false, yt_ok, dc_ok, broken);
      if(existing) existing.outerHTML = rowHtml;
      else if($('bench-list')) $('bench-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'BENCH_REGRESSION') {
      const idx = p[1], strat = p[2], broken = +p[3] || 0;
      if(!benchResults[strat]) benchResults[strat] = { idx, name: strat, ok: 0, total: 0, avg_ms: 0, top_fail: '-' };
      benchResults[strat].broken = broken;
      const existing = $('benchrow' + idx);
      if(existing){
        const it = benchResults[strat];
        existing.outerHTML = renderBenchRow(it.idx, it.name, it.ok, it.total, it.avg_ms, it.top_fail, false, it.yt_ok, it.dc_ok, broken);
      }
    } else if(p[0] === 'BENCH_VERIFY') {
      const strat = p[2] || '';
      if(typeof setProgress === 'function') setProgress(95);
      const badge = $('bench-badge');
      if(badge && strat){
        badge.hidden = false;
        badge.className = 'pill tonal';
        badge.textContent = t('Проверка лидера: {0}', typeof strategyName === 'function' ? strategyName(strat) : strat);
      }
    } else if(p[0] === 'BENCH_QUIC') {
      quic = {host:p[1], verdict:p[2]};
    } else if(p[0] === 'BENCH_GW_WARN') {
      const row = benchResults[p[2]];
      if(row) row.gatewayWarning = true;
    } else if(p[0] === 'BENCH_BEST') {
      gotBest = true;
      const strat = p[1], ok = +p[2] || 0, total = +p[3] || 0, avg_ms = +p[4] || 0;
      const best_yt = p[5] && p[5] !== '-' ? p[5] : null;
      const best_dc = p[6] && p[6] !== '-' ? p[6] : null;
      benchBestStrat = { name: strat, ok, total, avg_ms, best_yt, best_dc, quic };
      sortBenchList();
      renderBenchBest(strat, ok, total, avg_ms, best_yt, best_dc);
      const badge = $('bench-badge');
      if(badge){
        badge.hidden = false;
        badge.className = 'pill tonal';
        badge.textContent = t('Завершено ({0} стратегий)', benchTotalStrats);
      }
    }
  };

  let res = null;
  try {
    const sel = typeof getEffectiveBenchStrategies === 'function' ? getEffectiveBenchStrategies() : null;
    const args = ['bench-strategies', isBenchFast() ? '--fast' : '--full'];
    if(sel && sel.length) args.push('--strategies=' + sel.join(','));
    res = await ctlx(args, 2400000, onLine, { idleMs: 180000, maxMs: 2400000 });
  } finally {
    if(runToken !== benchRunToken) return;
    if(typeof setProgress === 'function') setProgress(null);
    benchRunning = false;
    const failed = !benchCancelled && ((res && res.code !== 0) || !gotBest);
    const timedOut = failed && res && (res.code === -1 || res.code === 124 || res.code === 143 || /таймаут|timeout/i.test(res.err || ''));
    if(benchCancelled || failed){
      const badge = $('bench-badge');
      if(badge){
        badge.hidden = false;
        badge.className = failed ? 'pill warn' : 'pill tonal';
        badge.textContent = benchCancelled
          ? t('Проверка остановлена')
          : (timedOut ? t('Превышено время ожидания') : t('Тестирование прервано'));
      }
      document.querySelectorAll('#bench-list .list-item').forEach(el => {
        if(el.querySelector('.spinner')){
          const liSec = el.querySelector('.li-secondary');
          if(liSec) liSec.textContent = timedOut ? t('Таймаут') : t('Прервано');
          const liTrail = el.querySelector('.li-trail');
          if(liTrail) liTrail.textContent = '—';
          const st = el.querySelector('.status');
          if(st){
            st.className = 'status warn';
            st.innerHTML = icon('close', 's16');
          }
        }
      });
      if(failed){
        ctlx(['probe-cancel'], 8000).catch(() => {});
        const msg = timedOut
          ? t('Тестирование прервано по таймауту')
          : (typeof errText === 'function' ? errText(res || {}, 'Тестирование не удалось') : t('Тестирование не удалось'));
        toast(msg);
      }
    }
    updateBenchButtons(false);
  }
}

async function applyBenchStrategy(name){
  if(typeof applyStrategy === 'function'){
    await applyStrategy(name);
    if(benchBestStrat){
      renderBenchBest(benchBestStrat.name, benchBestStrat.ok, benchBestStrat.total, benchBestStrat.avg_ms, benchBestStrat.best_yt, benchBestStrat.best_dc);
    }
  }
}

function copyBenchReport(){
  const title = t('Автоподбор стратегий');
  let rep = '### ' + title + ' (nfqws2-android)\n\n';
  if(benchBestStrat){
    if(benchBestStrat.quic){
      const {host, verdict} = benchBestStrat.quic;
      rep += t('QUIC для {0}', host) + ' — ' + (verdict === 'ok' ? 'OK' : t('Недоступно')) + '\n';
    }
    const bestTitle = typeof strategyName === 'function' ? strategyName(benchBestStrat.name) : benchBestStrat.name;
    rep += `*${t('Победитель')}:* ${bestTitle} (${benchBestStrat.name}) — ${benchBestStrat.ok}/${benchBestStrat.total}, ${benchBestStrat.avg_ms} ${t('мс')}\n\n`;
  }
  const sorted = Object.values(benchResults).sort((a, b) => b.ok - a.ok || a.avg_ms - b.avg_ms);
  if(!sorted.length){
    toast(t('Нет результатов для отчёта'));
    return;
  }
  for(const it of sorted){
    const title = typeof strategyName === 'function' ? strategyName(it.name) : it.name;
    const reasonsDict = typeof PROBE_REASON !== 'undefined' ? PROBE_REASON : {};
    const gwMsg = it.gatewayWarning ? ' [' + t('Риск разрыва Discord Gateway') + ']' : '';
    const brkMsg = it.broken ? ` [${t('Регрессия -{0}', it.broken)}]` : '';
    rep += `- ${title} (${it.name}): ${it.ok}/${it.total} (${it.avg_ms} ${t('мс')})` + (it.top_fail && it.top_fail !== '-' ? ` [${t(reasonsDict[it.top_fail] || it.top_fail)}]` : '') + brkMsg + gwMsg + '\n';
  }
  copyText(rep, t('Отчёт скопирован в буфер обмена'), t('Не удалось скопировать: выделите текст вручную'));
}

/* ══ What's new ══════════════════════════════════════════════════════════
   Show bottom sheet with changelog for current version on first launch. */
async function checkWhatsNew(){
  const v = S.version;
  if(!v) return;
  const seen = store.get('nfq_seen_ver');
  if(seen === v) return;
  store.set('nfq_seen_ver', v);
  if(seen && !openSheetId && !editorCtx) await openWhatsNew(true);
}
/* Extract section from changelog.md matching version header "### ... vX.Y.Z:" */
function whatsNewSection(md, version){
  const base = (version || '').replace(/^(v?\d+(?:\.\d+)*).*$/, '$1');
  const parts = md.split(/^### /m).slice(1).map(p => {
    const nl = p.indexOf('\n');
    return {head: p.slice(0, nl < 0 ? p.length : nl).trim(), body: nl < 0 ? '' : p.slice(nl + 1)};
  });
  const esc2 = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return parts.find(p => base && new RegExp('\\b' + esc2(base) + '\\b').test(p.head)) || parts[0] || null;
}
function mdInline(s){
  return esc(s).replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>').replace(/`([^`]+)`/g, '<code>$1</code>');
}
async function openWhatsNew(auto){
  const r = await ctlx(['changelog']);
  const sec = !r.code && whatsNewSection(r.out || '', S.version);
  if(!sec){ if(!auto) toast(errText(r, 'Список изменений недоступен')); return; }
  const blocks = sec.body.trim().split(/\n\s*\n/);
  const html = blocks.map(b => {
    const lines = b.split('\n').map(l => l.trim()).filter(Boolean);
    if(lines.length && lines.every(l => /^[-*] /.test(l))){
      return '<ul>' + lines.map(l => '<li>' + mdInline(l.replace(/^[-*] /, '')) + '</li>').join('') + '</ul>';
    }
    return '<p>' + lines.map(l => {
      if(/^[-*] /.test(l)) return '• ' + mdInline(l.replace(/^[-*] /, ''));
      return mdInline(l);
    }).join('<br>') + '</p>';
  }).join('');
  $('whatsnew-title').textContent = t('Что нового в {0}', (S.version || '').replace(/-.*$/, ''));
  setHTML('whatsnew-body', html, false);
  openSheet('whatsnew-sheet');
}

