/* nfqws2 WebUI - DPI detector and availability check */

const PROBE_REASON = {
  dns: 'DNS не отвечает',
  dns_fail: 'Ошибка DNS',
  reset: 'Соединение сброшено',
  tls_rst: 'TLS RST (сброс ClientHello)',
  tls_alert: 'TLS Alert (SNI блок)',
  tls_spoof: 'Подмена ответа (Spoof)',
  tls_mitm: 'Подмена сертификата (MITM)',
  ru_ca: 'Сертификат УЦ Минцифры (RU CA)',
  drop: 'Тихий сброс (Drop)',
  timeout: 'Нет ответа (Timeout)',
  isp_redir: 'Заглушка провайдера (RKN)',
  foreign_redir: 'Редирект на чужой сайт',
  ws_blocked: 'WebSocket Gateway заблокирован (ТСПУ)',
  not_http: 'Некорректный ответ HTTP',
  tls_block: 'Блокировка протокола TLS',
  peer_incompat: 'Несовместимость параметров TLS',
  refused: 'Соединение отклонено',
  tls: 'Ошибка TLS',
  quic_unsupported: 'QUIC не поддерживается',
  http_451: 'Ограничение CDN / Geo-блок (HTTP 451)',
  bad_body: 'Ответ не соответствует сайту (скрытая заглушка)',
  mtls_required: 'Требуется сертификат клиента (mTLS — не блок DPI)',
  freeze: 'TCP Freeze (16-20KB)',
  late_freeze: 'Late Freeze (26KB Cloudflare)',
  other: 'Ошибка'
};

const QUIC_QUIRK_HOSTS = ['youtube.com', 'googlevideo.com', 'ytimg.com', 'google.com', 'gstatic.com'];
const isQuicQuirkHost = h => !!(h && QUIC_QUIRK_HOSTS.some(q => h.includes(q)));

const PROTO_NAMES = {
  1: 'HTTP',
  2: 'TLS 1.2',
  3: 'TLS 1.3',
  4: 'QUIC'
};

const TLS_DIFF_TEXT = {
  tls13_failed: 'Не удалось установить TLS 1.3, TLS 1.2 доступен',
  tls12_failed: 'Не удалось установить TLS 1.2, TLS 1.3 доступен',
  both_failed: 'Не удалось установить TLS 1.2 и 1.3',
  inconclusive: 'Недостаточно данных для сравнения TLS',
  tls13_blocked: 'TLS 1.3 заблокирован ТСПУ, TLS 1.2 доступен',
  tls12_blocked: 'TLS 1.2 заблокирован ТСПУ, TLS 1.3 доступен',
  both_ok: 'Оба протокола (TLS 1.2 и 1.3) доступны',
  sni_case_bypass: 'ТСПУ фильтрует строковый SNI (открывается в верхнем регистре)',
  ip_drop: 'IP-блокировка / IP-дроп (стратегии nfqws2 бессильны, нужен туннель)',
  sni_filter: 'SNI-фильтр подтверждён (сервер отвечает с чужим SNI — обход применим)',
  both_blocked: 'Оба протокола (TLS 1.2 и 1.3) заблокированы'
};

const QUIC_STATUS_TEXT = {
  failed: 'QUIC недоступен, HTTPS доступен',
  blocked: 'QUIC (HTTP/3) глушится провайдером, HTTPS доступен',
  ok: 'QUIC (HTTP/3) доступен'
};

let testRunning = false;
let testCancelled = false;
let webViewAbortCtrl = null;
let currentTestTab = 'all';
let netInfoData = null;
let webResults = {};
let tcp16Results = {};
let dnsResults = {};
let tgResults = {};
let tgMedia = null, tgAffinity = null;
let testResultTab = '', testIncomplete = false;
/* White-SNI search: one row per operator, plus the denominator {total, blocked,
   ok}. `blocked` is what makes "не найдено" mean something — without it an empty
   list reads the same as a network where nothing was blocked. */
let wlResults = {};
let wlSum = null;
/* {measured, n} — the truth the DNS answers were judged against. `measured:
   false` means no encrypted resolver answered, so a plain stub answer cannot be
   told apart from the real one; the verdict card has to say so instead of
   reporting a clean DNS. */
let dnsTruth = null;
/* Which probe binary the last run found: curl, wget or none. Without curl the
   module can still measure HTTP, TLS and DoT, but DoH, TCP16 and
   QUIC all need it — the empty sections have to be explained, not just empty. */
let probeTool = '';
let quicStatusResult = null;
let tlsDiffResult = null;
let discoveredGoogleVideoCdn = null;
let discoveredGoogleVideoOrigin = null;
let discoveredGoogleVideoDelivery = null;
let discoveredGoogleVideoPool = null;
let testDomainTimer = null;

function cleanDomainInput(val){
  return (val || '').trim().toLowerCase()
    .replace(/^[a-z]+:\/\//, '')
    .replace(/\/.*$/, '')
    .replace(/:[0-9]+$/, '')
    .replace(/^www\./, '');
}

function clearTestDomain(){
  const input = $('test-domain');
  if(input) input.value = '';
  const clearBtn = $('test-domain-clear');
  if(clearBtn) clearBtn.hidden = true;
  const status = $('test-domain-status');
  if(status){ status.textContent = ''; status.className = 'helper'; }
  const action = $('test-domain-action');
  if(action){ action.hidden = true; action.innerHTML = ''; }
  if(testDomainTimer) clearTimeout(testDomainTimer);
}

function onTestDomainInput(val){
  const clearBtn = $('test-domain-clear');
  if(clearBtn) clearBtn.hidden = !val;

  if(testDomainTimer) clearTimeout(testDomainTimer);
  const status = $('test-domain-status');
  const action = $('test-domain-action');

  const domain = cleanDomainInput(val);
  if(!domain){
    if(status){ status.textContent = ''; status.className = 'helper'; }
    if(action){ action.hidden = true; action.innerHTML = ''; }
    return;
  }

  testDomainTimer = setTimeout(() => {
    checkTestDomain(domain);
  }, 300);
}

async function checkTestDomain(domain){
  if(!domain) return;
  const status = $('test-domain-status');
  const action = $('test-domain-action');

  if(!/^[a-z0-9.-]+\.(?:[a-z]{2,}|xn--[a-z0-9]{2,})$/.test(domain)){
    if(status){
      status.className = 'helper err';
      status.textContent = t('Некорректный домен');
    }
    if(action){ action.hidden = true; action.innerHTML = ''; }
    return;
  }

  if(status){
    status.className = 'helper';
    status.textContent = t('Проверка списков…');
  }

  try {
    const res = await ctl(['check-domain', domain]);
    const line = (res || '').trim().split('\n')[0] || '';
    const parts = line.split('\t');

    if(parts[0] === 'FOUND'){
      const lists = (parts[2] || '').split(',').filter(Boolean);
      if(status){
        status.className = 'helper';
        status.textContent = t('Домен найден в списках:');
      }
      if(action){
        action.hidden = false;
        let pillsHtml = '';
        for(const listName of lists){
          const isExclude = listName === 'exclude';
          const label = listName + '.list' + (isExclude ? ' (' + t('исключён из обхода') + ')' : '');
          pillsHtml += '<span class="pill tonal">' + esc(label) + '</span>';
        }
        action.innerHTML = pillsHtml;
      }
    } else if(parts[0] === 'NOT_FOUND'){
      if(status){
        status.className = 'helper';
        status.textContent = t('Отсутствует в списках');
      }
      if(action){
        action.hidden = false;
        action.innerHTML = '<button type="button" class="btn text with-icon state" onclick="addTestDomainToUser(' + jsArg(domain) + ')">' +
          icon('add', 's18') +
          '<span>' + esc(t('Добавить в user.list')) + '</span>' +
        '</button>';
      }
    } else {
      if(status){
        status.className = 'helper err';
        status.textContent = t('Некорректный домен');
      }
      if(action){ action.hidden = true; action.innerHTML = ''; }
    }
  } catch(e){
    if(status){
      status.className = 'helper err';
      status.textContent = t('Ошибка проверки домена');
    }
    if(action){ action.hidden = true; action.innerHTML = ''; }
  }
}

async function addTestDomainToUser(domain){
  if(!domain) return;
  try {
    await withBusy(['add-domain', domain]);
    toast(t('Домен добавлен в user.list'));
    await checkTestDomain(domain);
  } catch(e){
    toast(t('Не удалось добавить домен'));
  }
}

const TEST_TABS = [
  ['all', 'Все проверки'],
  ['web', 'Сайты'],
  ['ru', 'RU-сайты'],
  ['tcp16', 'TCP 16K'],
  ['whitelist', 'Белый SNI'],
  ['dns', 'DNS'],
  ['tg', 'Telegram']
];

function openTestTabMenu(anchor){
  openMenu(anchor, TEST_TABS.map(([k, label]) => ({
    label: t(label),
    icon: k === currentTestTab ? 'check' : '',
    onClick: () => selectTestTab(k)
  })));
}

let currentBenchTab = 'strategies';
const BENCH_TABS = ['strategies', 'reachability', 'domain'];

function selectBenchTab(tab){
  currentBenchTab = BENCH_TABS.includes(tab) ? tab : 'strategies';
  document.querySelectorAll('#bench-subtabs .chip[data-btab]').forEach(btn => {
    const on = btn.dataset.btab === currentBenchTab;
    btn.classList.toggle('selected', on);
    btn.setAttribute('aria-selected', on ? 'true' : 'false');
    btn.tabIndex = on ? 0 : -1;
    if(on && btn.parentElement?.scrollWidth > btn.parentElement?.clientWidth){
      btn.scrollIntoView({block: 'nearest', inline: 'nearest'});
    }
  });
  if($('bench-block')) $('bench-block').hidden = currentBenchTab !== 'strategies';
  if($('test-block')) $('test-block').hidden = currentBenchTab !== 'reachability';
  if($('test-sec-domain')) $('test-sec-domain').hidden = currentBenchTab !== 'domain';
  if(currentBenchTab === 'reachability' && !netInfoData) testInit();
}

function testInit(){
  selectTestTab(currentTestTab);
  stat(true).then(renderTestWarn);
  renderTestWarn();
  refreshNetInfo();
}

function selectTestTab(tab){
  const tabItem = TEST_TABS.find(x => x[0] === tab) || TEST_TABS[0];
  currentTestTab = tabItem[0];
  const lbl = $('test-tab-label');
  if(lbl) lbl.textContent = t(tabItem[1]);

  const showWeb = currentTestTab === 'all' || currentTestTab === 'web' || currentTestTab === 'ru';
  const showTcp = currentTestTab === 'all' || currentTestTab === 'tcp16';
  /* The white-SNI search is the one section that is not part of "all": it runs
     until it finds a name or exhausts the pool, so it would dominate a sweep.
     Its section is therefore tied to its own tab alone — visible and empty
     everywhere else would read as a broken run. */
  const showWl = currentTestTab === 'whitelist';
  const showDns = currentTestTab === 'all' || currentTestTab === 'dns';
  const showTg = currentTestTab === 'all' || currentTestTab === 'tg';

  if($('test-sec-web')) $('test-sec-web').hidden = !showWeb;
  if($('test-sec-tcp16')) $('test-sec-tcp16').hidden = !showTcp;
  if($('test-sec-wl')) $('test-sec-wl').hidden = !showWl;
  if($('test-sec-dns')) $('test-sec-dns').hidden = !showDns;
  if($('test-sec-tg')) $('test-sec-tg').hidden = !showTg;
  /* The verdict card belongs to the tab: the DNS tab must not keep showing a
     strategy autoselection left over from another one. */
  renderRecommendation();
  renderQuicIndicator();
}

/* net-info returns one TAB-separated line: NET ip loc isp asn iface gw dns status strategy; unknown is "-" */
const NET_FIELDS = ['ip', 'loc', 'isp', 'asn', 'iface', 'gw', 'dns', 'status', 'strategy'];
function parseNetInfo(out){
  const data = {};
  const line = (out || '').split('\n').find(l => l.startsWith('NET\t'));
  if(!line) return data;
  const p = line.split('\t');
  NET_FIELDS.forEach((k, i) => {
    const v = (p[i + 1] || '').trim();
    if(v && v !== '—' && v !== '-') data[k] = v;
  });
  return data;
}

async function refreshNetInfo(){
  const token = testRunToken;
  const ipEl = $('net-ip'), ispEl = $('net-isp'), badgeEl = $('net-badge');
  if(!ipEl || !ispEl) return;
  ispEl.textContent = t('Загрузка сети…');
  const r = await ctlx(['net-info'], 8000);
  if(token !== testRunToken) return;
  const data = parseNetInfo(r.out);
  if(!Object.keys(data).length){
    netInfoData = null;
    if(badgeEl) badgeEl.innerHTML = '';
    ipEl.textContent = '—';
    ispEl.textContent = t('Сетевые данные недоступны');
    return;
  }
  netInfoData = data;
  ipEl.textContent = data.ip ? `${data.ip} (${data.loc || '?'})` : t('Локальная сеть');
  const ispText = [data.isp, data.asn, data.dns ? `DNS: ${data.dns}` : ''].filter(Boolean).join(' · ');
  ispEl.textContent = ispText || t('Информация о провайдере отсутствует');

  if(badgeEl){
    const active = data.status === 'running';
    badgeEl.innerHTML = `<span class="status ${active ? 'ok' : 'info'}">${icon(active ? 'shield' : 'wifi', 's16')}</span>`;
  }
}

function renderTestWarn(){
  let w = '';
  if(S.running === false) w += banner('', 'info', S.paused
    ? (S.paused === '@vpn' || S.paused === 'vpn'
        ? t('Служба на паузе из-за активного VPN: проверяется прямое соединение, без обхода.')
        : (S.paused === '@wl'
            ? t('Служба на паузе из-за белых списков оператора: проверяется прямое соединение, без обхода.')
            : t('Служба на паузе в домашней Wi‑Fi: проверяется прямое соединение, без обхода.')))
    : t('Служба остановлена: проверяется прямое соединение, без обхода.'));
  if(probeTool === 'wget' || probeTool === 'none') w += banner('', 'warn',
    t('curl не найден. DoH, TCP16 и QUIC не измеряются. Для DoT используется системный TLS-клиент.'));
  setHTML('test-warn', w, false);
}

function testRow(i, h){
  return '<div class="list-item two-line" id="trow' + i + '">' +
    '<span class="status info" id="ti' + i + '"><span class="spinner sm"></span></span>' +
    '<span class="li-text"><span class="li-primary li-mono truncate">' + esc(h) + '</span>' +
      '<span class="li-secondary" id="ts' + i + '">' + esc(t('Проверка…')) + '</span></span>' +
    '<span class="li-trail li-value" id="tr' + i + '">…</span>' +
  '</div>';
}

function webCounts(list){
  const active = list.filter(x => !x.skip);
  return {ok:active.filter(x => x.ok), total:active.length, skipped:list.length - active.length};
}

function finishTestRow(i, res){
  const {ok, total:n, skipped} = webCounts(res);
  const h = webResults[i] && webResults[i].host;
  const quicOk = res.some(x => x.ok && x.proto === 4);
  const tlsBlocked = res.some(x => !x.ok && !x.skip && (x.proto === 2 || x.proto === 3));
  const isQuirkWarn = !!(isQuicQuirkHost(h) && ok.length > 0 && ok.length < n && quicOk && tlsBlocked);

  const incomplete = !n || res.length < webResults[i]?.expected;
  const badge = $('ti' + i);
  if(!badge) return;
  badge.className = incomplete ? 'status warn' : 'status ' + (ok.length === n && n > 0 ? 'ok' : (ok.length ? 'warn' : 'bad'));
  badge.innerHTML = icon(incomplete ? 'info' : ok.length === n && n > 0 ? 'check' : (ok.length ? 'warn' : 'close'), 's16');
  const tr = $('tr' + i);
  if(tr) tr.textContent = ok.length + '/' + n;

  const failedProtos = res.filter(x => !x.ok && !x.skip).map(x => {
    const pName = probeTool === 'wget' && x.proto === 2 ? 'HTTPS' : PROTO_NAMES[x.proto];
    const rName = t(PROBE_REASON[x.reason] || PROBE_REASON.other);
    return pName ? `${pName}: ${rName}` : rName;
  });
  const reasons = [...new Set(failedProtos)];

  const ts = $('ts' + i);
  if(ts) {
    const avg = ok.length ? t('{0} мс в среднем', Math.round(ok.reduce((a, x) => a + x.ms, 0) / ok.length)) : '';
    let details = avg + (avg && reasons.length ? ' · ' : '') + reasons.join(', ');
    if(skipped) details += (details ? ' · ' : '') + t('Пропущено') + ' ' + skipped;
    if(incomplete) details += (details ? ' · ' : '') + t('Проверка не завершена');
    if(isQuirkWarn){
      details += (details ? ' · ' : '') + t('QUIC/HTTP работает (внешний TLS curl может рваться под обходом)');
    }
    if(h && (h.includes('googlevideo') || h.includes('youtube')) && discoveredGoogleVideoCdn){
      details += (details ? ' · ' : '') + 'CDN: ' + discoveredGoogleVideoCdn;
    }
    ts.textContent = details;
  }
}

function renderTcp16Row(i, provider, ip, port, status, detail){
  const isClean = status === 'clean';
  const isDetected = status === 'detected';
  const uncertain = status === 'inconclusive';
  const isEarly = status === 'early';
  const isTls = status === 'tls';
  const stClass = isClean ? 'ok' : (isDetected ? 'bad' : ((isEarly || isTls) ? 'warn' : 'info'));
  const icName = isClean ? 'check' : (isDetected ? 'warn' : 'close');
  /* `early` is a session that died before the window — its own reason, not a
     volume filter; `tls` is a handshake failure, which is not "unreachable"
     either: the host answered, just not with a certificate we accept. */
  const trailText = uncertain ? '—' : isClean ? `${detail || 'OK'}`
    : (isDetected ? t('Блок @ {0}', detail)
    : (isEarly ? t('Обрыв @ {0}', detail)
    : (isTls ? t('TLS-сбой') : t('Недоступен'))));
  const secondary = uncertain ? t('Неполное измерение TCP16') : isClean ? t('Чисто, передача данных стабильна')
    : (isDetected ? t('Обрыв сессии ТСПУ после {0}', detail)
    : (isEarly ? t('Сессия оборвалась до окна 16–20 КБ')
    : (isTls ? t('Хост ответил, но рукопожатие не прошло')
    : t('Хост недоступен'))));
  return '<div class="list-item two-line" id="tcprow' + i + '">' +
    '<span class="status ' + stClass + '">' + icon(icName, 's16') + '</span>' +
    '<span class="li-text">' +
      '<span class="li-primary truncate">' + esc(provider.replace(/_/g, ' ')) + ' <span class="muted li-mono">(' + esc(ip) + ')</span></span>' +
      '<span class="li-secondary">' + esc(secondary) + '</span>' +
    '</span>' +
    '<span class="li-trail ' + (isDetected ? 't-label-medium bad' : 'li-value') + '">' + esc(trailText) + '</span>' +
  '</div>';
}

/* Test 4 is a search, not a sweep, so the row reports what the search ended
   with: a name that passes the filter, a filter that does not look at the name
   at all, a pool that ran out, or an operator that started dropping our
   connections. Those four must never collapse into one "нет". */
function renderWlRow(i, as, provider, ip, status, detail){
  const isClean = status === 'clean';
  const isFound = status === 'found';
  const isBanned = status === 'banned';
  const isVolume = status === 'volume';
  const good = isClean || isFound;
  const stClass = good ? 'ok' : ((isBanned || isVolume) ? 'warn' : 'bad');
  const icName = good ? 'check' : ((isBanned || isVolume) ? 'warn' : 'close');
  const secondary = isClean ? t('Все цели оператора прошли ({0})', detail || '0')
    : (isFound ? t('Фильтр пропускает: {0}', detail || '')
    : (isVolume ? t('Фильтр режет по объёму — имя не поможет, нужна сегментация')
    : (isBanned ? t('Все попытки упали до рукопожатия — перебор остановлен')
    : t('Перебрано {0} имён без успеха', detail || '0'))));
  const trail = isFound ? t('Найдено') : (isClean ? t('Чисто')
    : (isVolume ? t('Объём') : (isBanned ? t('Бан') : t('Нет'))));
  const sub = (provider && provider !== '-')
    ? provider.replace(/_/g, ' ') + ((ip && ip !== '-') ? ' · ' + ip : '')
    : '';
  return '<div class="list-item two-line" id="wlrow' + i + '">' +
    '<span class="status ' + stClass + '">' + icon(icName, 's16') + '</span>' +
    '<span class="li-text">' +
      '<span class="li-primary truncate">' + esc(as) + (sub ? ' <span class="muted li-mono">(' + esc(sub) + ')</span>' : '') + '</span>' +
      '<span class="li-secondary">' + esc(secondary) + '</span>' +
    '</span>' +
    '<span class="li-trail li-value">' + esc(trail) + '</span>' +
  '</div>';
}

/* The denominator: "из 14 операторов заблокировано 2, имя найдено для 1".
   Without it an empty list is indistinguishable from an unmeasured run. */
function renderWlSummary(){
  const el = $('test-wl-sum');
  if(!el) return;
  if(!wlSum){ el.hidden = true; el.innerHTML = ''; return; }
  const { total, blocked, ok } = wlSum;
  let text;
  if(total === 0) text = t('Целей для проверки не нашлось');
  else if(blocked === 0) text = t('Из {0} операторов не заблокирован ни один', total);
  else text = t('Заблокировано {0} из {1}; имя подошло для {2}', blocked, total, ok);
  el.innerHTML = '<div class="list-item"><span class="li-icon plain">' +
    '<svg aria-hidden="true" class="icon s24"><use href="#i-shield"/></svg></span>' +
    '<span class="li-text"><span class="li-primary">' + esc(text) + '</span></span></div>';
  el.hidden = false;
}

/* Telegram is the one service whose blocking is measured per data centre: a
   blocked DC and a blocked IP of a working DC look the same from a browser, so
   the row names the DC and the address it answered from. */
function renderTgRow(i, name, ip, status, detail){
  const isOk = status === 'ok';
  const ms = isOk ? (parseInt(detail, 10) || 0) : 0;
  return '<div class="list-item two-line" id="tgrow' + i + '">' +
    '<span class="status ' + (isOk ? 'ok' : 'bad') + '">' + icon(isOk ? 'check' : 'close', 's16') + '</span>' +
    '<span class="li-text">' +
      '<span class="li-primary truncate">' + esc(name) + ' <span class="muted li-mono">(' + esc(ip) + ')</span></span>' +
      '<span class="li-secondary">' + esc(isOk ? t('Дата-центр отвечает по TCP') : t('Соединение не подтверждено')) + '</span>' +
    '</span>' +
    '<span class="li-trail li-value">' + esc(isOk ? ms + ' ms' : '—') + '</span>' +
  '</div>';
}

function renderTgMediaRow(status, speed){
  const isOk = status === 'ok';
  const isSkip = status === 'skip';
  const stClass = isOk ? 'ok' : (isSkip ? 'info' : 'bad');
  return '<div class="list-item" id="tgmedia">' +
    '<span class="status ' + stClass + '">' + icon(isOk ? 'check' : (isSkip ? 'info' : 'close'), 's16') + '</span>' +
    '<span class="li-text"><span class="li-primary">' + esc(t('Скорость медиа Telegram')) + '</span></span>' +
    '<span class="li-trail li-value">' + esc(isSkip ? '—' : (isOk ? speed : t('Недоступно'))) + '</span>' +
  '</div>';
}

const DNS_SUBSTITUTED = ['stub', 'nxdomain', 'empty'];

// An older controller reported "ok" for a completed connection without a
// DNS message. Only "answered" denotes three verified A responses.
function dotFailed(state){
  return !!state && !['none','answered','ok','tls','skip','no_ca','cert','mitm'].includes(state);
}

function dotText(state){
  switch(state){
    case 'answered': return t('Получены три ответа с IPv4-адресами');
    case 'partial': return t('Частично');
    case 'nxdomain': case 'refused': case 'servfail': return state.toUpperCase();
    case 'nodata': return t('Нет записей A');
    case 'invalid': return t('Некорректный ответ DNS');
    case 'timeout': return t('Нет ответа (Timeout)');
    case 'connect': return t('Соединение не подтверждено');
    case 'tls_failed': return t('Ошибка TLS');
    case 'no_reply': return t('TLS установлен, полный ответ DNS не получен');
    case 'cert': return t('Ошибка сертификата');
    case 'no_ca': return t('Нет CA');
    case 'skip': return t('Пропущено');
    case 'mitm': return t('MITM');
    default:
      if(/^rcode\d+$/.test(state)) return 'RCODE ' + state.slice(5);
      if(/^[\d.,]+$/.test(state)) return state.replace(/,/g, ', ');
      return t('Сбой');
  }
}

function dotDetails(replies){
  return (replies || []).map(field => {
    const [host, value] = field.split('=');
    return host + ' — ' + dotText(value || 'invalid');
  });
}

function dnsStats(rows){
  const count = test => rows.filter(test).length;
  return {
    subst: count(r => DNS_SUBSTITUTED.includes(r.subst)),
    compared: count(r => r.udp === 'ok' && ['ok','filtered',...DNS_SUBSTITUTED].includes(r.subst)),
    filtered: count(r => r.subst === 'filtered'),
    udp: count(r => r.udp === 'fail'),
    dot: count(r => dotFailed(r.dot)),
    dotAnswered: count(r => r.dot === 'answered'),
    dotMeasured: count(r => r.dot && !['none','skip','ok','tls'].includes(r.dot)),
    dotSkipped: count(r => r.dot === 'skip'),
    doh: count(r => r.doh === 'fail' || r.doh === 'partial'),
    cert: count(r => r.doh === 'cert' || r.dot === 'cert'),
    mitm: count(r => r.doh === 'mitm' || r.dot === 'mitm'),
    dohMitm: count(r => r.doh === 'mitm'),
    noCa: count(r => r.dot === 'no_ca' || r.doh === 'no_ca'),
    missing: count(r => r.udp !== 'none' && (r.udp === 'skip' || ['unknown','timeout'].includes(r.subst))),
    tlsOnly: count(r => r.dot === 'tls' || r.dot === 'ok')
  };
}

function dnsCountsText(c){
  return t('Совпадения {0}/{1}, тайм-ауты {2}, без эталона {3}', c.matched, c.compared, c.timeouts, c.unknown);
}

function dnsTransportText(udp, doh, dot){
  const protoText = v => {
    switch(v){
      case 'ok': return 'OK';
      case 'mitm': return t('MITM');
      case 'cert': return t('Ошибка сертификата');
      case 'no_ca': return t('Нет CA');
      case 'partial': return t('Частично');
      default: return t('Сбой');
    }
  };
  const proto = (v, label) => (v && v !== 'none') ? [label + ': ' + protoText(v)] : [];
  return ['UDP: ' + (udp === 'ok' ? 'OK' : (udp === 'fail' ? t('Сбой') : '—'))]
    .concat(proto(doh, 'DoH'), dot === 'tls' ? [t('Только TLS на порту 853')] :
      dot === 'ok' ? [t('Ответ DNS на порту 853 не проверен')] :
      dot && dot !== 'none' ? ['DoT: ' + dotText(dot)] : []).join(' · ');
}

function renderDnsRow(i, name, ip, udp, doh, dot, subst, detail, dnsCounts, replies){
  const isSubst = DNS_SUBSTITUTED.includes(subst);
  const isWarn = !isSubst && (udp === 'fail' || udp === 'skip' ||
    (udp === 'ok' && ['timeout','filtered','unknown'].includes(subst)) ||
    dotFailed(dot) || [doh,dot].some(v => ['fail','partial','cert','mitm'].includes(v)));
  const unavailable = dot === 'skip' || [doh,dot].includes('no_ca') || udp === 'skip' ||
    (udp === 'ok' && subst === 'unknown') || (udp === 'none' && doh === 'none' && dot === 'none');
  const stClass = isSubst ? 'bad' : isWarn ? 'warn' : unavailable ? 'info' : 'ok';
  const icName = isSubst ? 'warn' : isWarn ? 'close' : unavailable ? 'info' : 'check';
  let sub = dnsTransportText(udp, doh, dot);
  if(isSubst || subst === 'filtered' || subst === 'timeout') sub += ' · ' + detail;
  if(dnsCounts && (dnsCounts.timeouts || dnsCounts.unknown)) sub += ' · ' + dnsCountsText(dnsCounts);
  const trail = isSubst ? t('ПОДМЕНА') : subst === 'filtered' ? t('ФИЛЬТР') :
    unavailable ? '—' : isWarn ? t('СБОЙ') : 'OK';
  const ipTag = (ip && ip !== '-') ? ' <span class="muted li-mono">(' + esc(ip) + ')</span>' : '';
  const answers = dotDetails(replies);
  const expanded = answers.length ? '<details class="dot-answers li-secondary"><summary>' +
    esc(t('Ответы DoT')) + '</summary>' + answers.map(s => '<div>' + esc(s) + '</div>').join('') + '</details>' : '';
  return '<div class="list-item two-line" id="dnsrow' + i + '">' +
    '<span class="status ' + stClass + '">' + icon(icName, 's16') + '</span>' +
    '<div class="li-text">' +
      '<span class="li-primary truncate">' + esc(name.replace(/_/g, ' ')) + ipTag + '</span>' +
      '<span class="li-secondary">' + esc(sub) + '</span>' + expanded +
    '</div>' +
    '<span class="li-trail ' + (isSubst ? 't-label-medium bad' : 'li-value') + '">' + esc(trail) + '</span>' +
  '</div>';
}

function startBenchFromRec(){
  const wasBench = typeof currentPage !== 'undefined' && currentPage === 'bench';
  if(typeof selectBenchTab === 'function') selectBenchTab('strategies');
  navigate('bench');
  setTimeout(() => {
    const el = $('bench-block');
    if(el) el.scrollIntoView({ behavior: 'smooth' });
    if(typeof runBench === 'function') runBench();
  }, wasBench ? 0 : 150);
}

function resetTestResults(){
  ['tr', 'test-tcp16-list', 'test-wl-list', 'test-dns-list', 'test-tg-list'].forEach(id => {
    const el = $(id);
    if(el){ el.innerHTML = ''; el._html = ''; }
  });
  /* The summary is a list of its own and stays hidden until a run fills it, so
     clearing its markup is not enough — a stale total would outlive the rows. */
  if($('test-wl-sum')){ $('test-wl-sum').innerHTML = ''; $('test-wl-sum').hidden = true; }
  webResults = {}; tcp16Results = {}; wlResults = {}; wlSum = null; dnsResults = {}; tgResults = {}; tgMedia = null; tgAffinity = null; dnsTruth = null; probeTool = '';
  quicStatusResult = null; tlsDiffResult = null; discoveredGoogleVideoCdn = null; discoveredGoogleVideoOrigin = null; discoveredGoogleVideoDelivery = null; discoveredGoogleVideoPool = null;
  const recEl = $('test-recommendation');
  if(recEl){ recEl.hidden = true; recEl.innerHTML = ''; }
  const quicEl = $('test-quic-status');
  if(quicEl){ quicEl.hidden = true; quicEl.innerHTML = ''; }
}

let testRunToken = 0;

async function stopTest(){
  if(!testRunning || testCancelled) return;
  testCancelled = true;
  const token = ++testRunToken;
  testIncomplete = true;
  if(webViewAbortCtrl){
    try { webViewAbortCtrl.abort(); } catch(_){}
  }
  const tb = $('tb');
  if(tb){
    tb.disabled = true;
    tb.innerHTML = '<span class="spinner"></span><span>' + esc(t('Остановка…')) + '</span>';
  }
  try {
    const result = await ctlx(['probe-cancel']);
    toast(result.code ? t('Не удалось подтвердить остановку') : t('Проверка остановлена'));
  } catch(_) {
    toast(t('Не удалось подтвердить остановку'));
  } finally {
    if(token === testRunToken) finishProbeRun();
  }
}

async function loadGoogleVideoCdn(runToken){
  try {
    const r = await ctlx(['googlevideo-discovery']);
    if(testCancelled || (runToken != null && runToken !== testRunToken)) return;
    if(r.code === 0 && r.out){
      const mVid = r.out.match(/GOOGLEVIDEO_VIDEO\t([^\r\n]+)/);
      if(mVid && mVid[1]) discoveredGoogleVideoDelivery = mVid[1].trim();
      const mPoolSum = r.out.match(/GOOGLEVIDEO_POOL_SUM\t([^\t\r\n]+)\t([^\r\n]+)/);
      if(mPoolSum){
        discoveredGoogleVideoPool = {
          tlsSummary: mPoolSum[1].trim(),
          httpSummary: mPoolSum[2].trim(),
          rows: r.out.split(/\r?\n/)
            .filter(ln => ln.startsWith('GOOGLEVIDEO_POOL\t'))
            .map(ln => {
              const p = ln.split('\t');
              return { idx: p[1], host: p[2], ip: p[3], tlsOk: p[4] === '1', httpOk: p[5] === '1' };
            })
        };
      }
      const mOrig = r.out.match(/GOOGLEVIDEO_ORIGIN\t([^\t\r\n]+)\t([^\r\n]+)/);
      if(mOrig){
        discoveredGoogleVideoOrigin = {
          ip: mOrig[1] && mOrig[1] !== '—' ? mOrig[1].trim() : '',
          kind: (mOrig[2] || 'unknown').trim()
        };
      }
      const m = r.out.match(/GOOGLEVIDEO_CDN\t([^\r\n]+)/);
      if(m && m[1] && m[1] !== '—'){
        discoveredGoogleVideoCdn = m[1].trim();
        Object.keys(webResults).forEach(idx => {
          const item = webResults[idx];
          if(item && item.host && (item.host.includes('googlevideo') || item.host.includes('youtube'))){
            const ts = $('ts' + idx);
            if(ts && ts.textContent && !ts.textContent.includes('CDN:')){
              ts.textContent += (ts.textContent ? ' · ' : '') + 'CDN: ' + discoveredGoogleVideoCdn;
            }
          }
        });
        renderQuicIndicator();
      } else if(discoveredGoogleVideoOrigin){
        renderQuicIndicator();
      }
    }
  } catch(_){}
}

async function runTest(){
  if(testRunning){
    await stopTest();
    return;
  }

  let targetDomain = '';
  const domainInput = $('test-domain');
  if(['all','web','ru'].includes(currentTestTab) && domainInput && domainInput.value.trim()){
    targetDomain = cleanDomainInput(domainInput.value);
    if(!/^[a-z0-9.-]+\.(?:[a-z]{2,}|xn--[a-z0-9]{2,})$/.test(targetDomain)){
      toast(t('Некорректный домен'));
      domainInput.focus();
      return;
    }
  }

  testRunning = true;
  testCancelled = false;
  const runToken = ++testRunToken;
  webViewAbortCtrl = new AbortController();

  const tb = $('tb');
  if(tb){
    tb.disabled = false;
    tb.classList.add('danger');
    tb.innerHTML = icon('stop', 's18') + '<span>' + esc(t('Остановить')) + '</span>';
  }
  if($('test-empty')) $('test-empty').hidden = true;

  resetTestResults();
  testResultTab = currentTestTab;
  testIncomplete = true;
  const dnsCountsByIndex = {}, dotByIndex = {};
  const hosts = [];
  let tool = '';

  const onLine = l => {
    if(testCancelled || runToken !== testRunToken) return;
    const p = l.split('\t');
    if(p[0] === 'tool') {
      tool = p[1];
      if(probeTool !== p[1]){
        probeTool = p[1] || '';
        renderTestWarn();
      }
    } else if(p[0] === 'H') {
      hosts[+p[1]] = p[2];
      webResults[p[1]] = {host: p[2], list: [], expected:4};
      $('tr').insertAdjacentHTML('beforeend', testRow(p[1], p[2]));
    } else if(p[0] === 'R' && webResults[p[1]]) {
      const v = (p[3] || '').split(' ');
      const proto = +p[2] || (webResults[p[1]].list.length + 1);
      const isOk = v[0] === 'ok';
      const isSkip = v[0] === 'skip';
      const resItem = isOk
        ? { ok: true, ms: +v[1] || 0, proto }
        : (isSkip
            ? { ok: false, skip: true, reason: v[1] || 'skip', proto }
            : { ok: false, reason: v[1] || 'other', proto });
      webResults[p[1]].list.push(resItem);
      const {ok, total} = webCounts(webResults[p[1]].list);
      const rowEl = $('tr' + p[1]);
      if(rowEl) rowEl.textContent = ok.length + '/' + total;
      if(hosts.length > 0 && typeof setProgress === 'function'){
        const doneCount = Object.values(webResults).filter(x => x.list && x.list.length >= 4).length;
        setProgress(10 + (doneCount / hosts.length) * 80);
      }
      if(webResults[p[1]].list.length === 4) finishTestRow(p[1], webResults[p[1]].list);
    } else if(p[0] === 'T16') {
      const idx = p[1], provider = p[2], ip = p[3], port = p[4], st = p[5], detail = p[6];
      tcp16Results[idx] = {provider, ip, port, status: st, detail};
      const existing = $('tcprow' + idx);
      const rowHtml = renderTcp16Row(idx, provider, ip, port, st, detail);
      if(existing) existing.outerHTML = rowHtml;
      else if($('test-tcp16-list')) $('test-tcp16-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'T16_DL') {
      const idx = 'dl', provider = 'Download_Stream_(CF)', ip = 'speed.cloudflare.com', port = '443', st = p[1], detail = p[2];
      tcp16Results[idx] = {provider, ip, port, status: st, detail};
      const existing = $('tcprow' + idx);
      const rowHtml = renderTcp16Row(idx, provider, ip, port, st, detail);
      if(existing) existing.outerHTML = rowHtml;
      else if($('test-tcp16-list')) $('test-tcp16-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'WL_SUM') {
      wlSum = { total: +p[1] || 0, blocked: +p[2] || 0, ok: +p[3] || 0 };
      renderWlSummary();
    } else if(p[0] === 'WL') {
      const idx = p[1], as = p[2], provider = p[3], ip = p[4], st = p[5], detail = p[6];
      wlResults[idx] = {as, provider, ip, status: st, detail};
      const existing = $('wlrow' + idx);
      const rowHtml = renderWlRow(idx, as, provider, ip, st, detail);
      if(existing) existing.outerHTML = rowHtml;
      else if($('test-wl-list')) $('test-wl-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'TG') {
      const idx = p[1], name = p[2], ip = p[3], st = p[4], detail = p[5];
      tgResults[idx] = {name, ip, status: st, detail:st === 'ok' ? parseInt(detail, 10) : detail};
      const existing = $('tgrow' + idx);
      const rowHtml = renderTgRow(idx, name, ip, st, detail);
      if(existing) existing.outerHTML = rowHtml;
      else if($('test-tg-list')) $('test-tg-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'TG_AFFINITY') {
      tgAffinity = p[3] === 'primary_media' ? {name:p[1], latency:p[4]} : null;
    } else if(p[0] === 'TG_MEDIA') {
      tgMedia = {status:p[1], speed:p[2]};
      if($('test-tg-list')) $('test-tg-list').insertAdjacentHTML('beforeend', renderTgMediaRow(p[1], p[2]));
    } else if(p[0] === 'DNS_TRUTH') {
      dnsTruth = { measured: p[1] === 'measured', partial: p[1] === 'partial', n: +p[2] || 0 };
    } else if(p[0] === 'DNS_DOT' && p.length === 5) {
      dotByIndex[p[1]] = p.slice(2);
    } else if(p[0] === 'DNS_COUNTS') {
      dnsCountsByIndex[p[1]] = {compared:+p[2], matched:+p[3], timeouts:+p[4], unknown:+p[5]};
    } else if(p[0] === 'DNS') {
      const idx = p[1], name = p[2], ip = p[3], udp = p[4], doh = p[5], dot = p[6], subst = p[7], detail = p[8];
      dnsResults[idx] = {name, ip, udp, doh, dot, subst, detail, counts:dnsCountsByIndex[idx], replies:dotByIndex[idx]};
      const existing = $('dnsrow' + idx);
      const rowHtml = renderDnsRow(idx, name, ip, udp, doh, dot, subst, detail, dnsCountsByIndex[idx], dotByIndex[idx]);
      if(existing) existing.outerHTML = rowHtml;
      else if($('test-dns-list')) $('test-dns-list').insertAdjacentHTML('beforeend', rowHtml);
    } else if(p[0] === 'QUIC_STATUS') {
      const idx = p[1], host = p[2], verdict = p[3], desc = p[4];
      quicStatusResult = quicStatusResult || {};
      quicStatusResult[host] = { verdict, desc: QUIC_STATUS_TEXT[verdict] ? t(QUIC_STATUS_TEXT[verdict]) : t(desc || '') };
      renderQuicIndicator();
    } else if(p[0] === 'TLS_DIFF') {
      const idx = p[1], host = p[2], verdict = p[3], desc = p[4];
      tlsDiffResult = tlsDiffResult || {};
      tlsDiffResult[host] = { verdict, desc: TLS_DIFF_TEXT[verdict] ? t(TLS_DIFF_TEXT[verdict]) : t(desc || '') };
      renderQuicIndicator();
    }
  };

  try {
    await stat(true);
    if(runToken !== testRunToken) return;
    renderTestWarn();
    await refreshNetInfo();
    if(testCancelled || runToken !== testRunToken) return;
    if(['all','web','ru'].includes(testResultTab)) loadGoogleVideoCdn(runToken);

    const args = ['probe-dpi', testResultTab];
    if(targetDomain) args.push(targetDomain);
    /* Budgets follow the number of targets each tab sweeps, not one number for
       all: the DNS tab probes 44 resolvers over three transports, TCP16 walks
       110 targets on two connections each, and "all" is the sum of them. The
       old flat 180 s cut the TCP16 sweep short on every run. The white-SNI tab
       pays for the baseline twice over — a handshake and a 20 KB request per
       target — and then for the search, which only runs where something is
       blocked. */
    const budget = testResultTab === 'all' ? 480000
      : (testResultTab === 'whitelist' ? 420000
      : ((testResultTab === 'web' || testResultTab === 'ru') ? 240000 : 300000));
    const r = await ctlx(args, budget, onLine);
    if(!testCancelled && runToken === testRunToken){
      if((tool === 'none' || (r.code && !hosts.length)) && ['web','ru','all'].includes(testResultTab)){
        await runTestWebView(targetDomain, runToken);
        if(runToken === testRunToken) testIncomplete = testResultTab === 'all';
      } else {
        testIncomplete = !!r.code || (tool === 'none' && testResultTab !== 'dns');
        Object.keys(webResults).forEach(i => {
          if(webResults[i].list.length < 4) {
            finishTestRow(i, webResults[i].list);
          }
        });
      }
    }
  } finally {
    if(runToken === testRunToken) finishProbeRun();
  }
}

function finishProbeRun(){
  const tb = $('tb');
  webViewAbortCtrl = null;
  if(typeof setProgress === 'function') setProgress(null);
  testRunning = false;
  if(testCancelled){
    document.querySelectorAll('#tr .list-item, #test-tcp16-list .list-item, #test-dns-list .list-item, #test-tg-list .list-item').forEach(el => {
      if(el.querySelector('.spinner')){
        const liSec = el.querySelector('.li-secondary');
        if(liSec) liSec.textContent = t('Прервано');
        const liTrail = el.querySelector('.li-trail');
        if(liTrail) liTrail.textContent = '—';
        const st = el.querySelector('.status');
        if(st){
          st.className = 'status warn';
          st.innerHTML = icon('close', 's16');
        }
      }
    });
  }
  if(tb){
    tb.classList.remove('danger');
    tb.disabled = false;
    tb.innerHTML = icon('play', 's18') + '<span>' + esc(t('Проверить снова')) + '</span>';
  }
  renderQuicIndicator();
  if(!testCancelled) renderRecommendation();
}

/* Fallback: fetch from the WebView */
async function probeFetch(u, signal){
  const t0 = performance.now();
  try {
    await fetch('https://' + u + (u.includes('?') ? '&' : '?') + '_=' + Date.now() + Math.random(),
      {mode: 'no-cors', cache: 'no-store', credentials: 'omit', signal});
    return {ok: true, ms: performance.now() - t0};
  } catch(e) {
    return {ok: false, reason: signal && signal.aborted ? 'timeout' : 'reset'};
  }
}

async function runTestWebView(targetDomain, runToken = testRunToken){
  const signal = webViewAbortCtrl?.signal;
  const cancelled = () => testCancelled || runToken !== testRunToken || signal?.aborted;
  setHTML('test-warn', $('test-warn').innerHTML + banner('', 'warn',
    t('На устройстве нет curl или busybox wget с TLS — проверка идёт через WebView и показывает лишь приблизительную картину.')), false);
  let hosts;
  if(targetDomain){
    hosts = [targetDomain];
  } else {
    const listName = testResultTab === 'ru' ? 'probe_ru' : 'probe_hosts';
    const r = await ctlx(['get-list', listName]);
    hosts = (r.code ? '' : r.out).split('\n').map(s => s.trim()).filter(s => s && s[0] !== '#');
  }
  if(cancelled()) return;
  setHTML('tr', hosts.map((h, i) => testRow(i, h)).join(''), false);
  if(!hosts.length){
    if($('test-empty')) $('test-empty').hidden = false;
    if($('test-empty-title')) $('test-empty-title').textContent = t('probe_hosts.list пуст');
    return;
  }
  for(let i = 0; i < hosts.length; i++){
    if(cancelled()) return;
    const h = hosts[i];
    const out = [];
    for(let k = 0; k < 3; k++){
      if(cancelled()) return;
      const subCtrl = new AbortController();
      const onParentAbort = () => subCtrl.abort();
      if(signal) signal.addEventListener('abort', onParentAbort);
      const tm = setTimeout(() => subCtrl.abort(), 6000);
      try {
        out.push(await probeFetch(h, subCtrl.signal));
      } finally {
        clearTimeout(tm);
        if(signal) signal.removeEventListener('abort', onParentAbort);
      }
    }
    if(cancelled()) return;
    webResults[i] = { host: h, list: out };
    if(typeof setProgress === 'function') setProgress(((i + 1) / hosts.length) * 100);
    finishTestRow(i, out);
  }
}

/* Result analysis and strategy recommendation */
function analyzeProbeResults(webRes, tcp16Res, dnsRes, tlsDiffRes){
  const webKeys = Object.keys(webRes || {});
  const tcpKeys = Object.keys(tcp16Res || {});
  const dnsKeys = Object.keys(dnsRes || {});
  const tlsObj = tlsDiffRes !== undefined ? (tlsDiffRes || {}) : (typeof tlsDiffResult !== 'undefined' && tlsDiffResult ? tlsDiffResult : {});

  if(!webKeys.length && !tcpKeys.length && !dnsKeys.length) return null;

  let totalWeb = 0, incompleteWeb = 0, partialWeb = 0;
  let okWeb = 0;
  let rstCount = 0;
  let alertCount = 0;
  let dropCount = 0;
  let freezeCount = 0;
  let otherFailWeb = 0;

  webKeys.forEach(k => {
    const list = (webRes[k].list || []).filter(x => !x.skip);
    if(!list.length || webRes[k].list.length < webRes[k].expected){
      incompleteWeb++;
      return;
    }
    totalWeb++;
    const oks = list.filter(x => x.ok);
    const quicQuirkOk = isQuicQuirkHost(webRes[k].host) && oks.some(x => x.proto === 4);
    const reasons = list.filter(x => !x.ok).map(x => x.reason);
    const mtlsOnly = reasons.length > 0 && reasons.every(r => r === 'mtls_required');
    if(oks.length && reasons.length && !mtlsOnly) partialWeb++;
    if(oks.length === list.length || quicQuirkOk || mtlsOnly) {
      okWeb++;
    } else if(!oks.length){
      if(reasons.some(r => r === 'freeze' || r === 'late_freeze')) freezeCount++;
      else if(reasons.some(r => r === 'tls_alert')) alertCount++;
      else if(reasons.some(r => r === 'tls_rst' || r === 'reset')) rstCount++;
      else if(reasons.some(r => r === 'drop' || r === 'timeout')) dropCount++;
      else otherFailWeb++;
    }
  });

  let tcp16Detected = freezeCount;
  let tcp16Clean = 0;
  tcpKeys.forEach(k => {
    const st = tcp16Res[k].status;
    if(st === 'detected') tcp16Detected++;
    else if(st === 'clean') tcp16Clean++;
  });

  const dns = dnsStats(Object.values(dnsRes || {}));
  const {subst:dnsHijacked, udp:dnsUdpBlocked, dot:dnsDotBlocked} = dns;

  const tlsVerdicts = Object.values(tlsObj).map(x => x && x.verdict).filter(Boolean);
  const hasIpDrop = tlsVerdicts.includes('ip_drop');
  const hasSniFilter = tlsVerdicts.includes('sni_filter');

  const failWeb = totalWeb - okWeb;
  const incompleteTcp = tcpKeys.some(k => !['clean','detected'].includes(tcp16Res[k].status));
  const incompleteDns = dnsKeys.length && (dns.subst || dns.missing || dns.udp || dns.doh || dns.dot ||
    dns.cert || dns.mitm || dns.noCa || dns.filtered || dns.dotSkipped || dns.tlsOnly || !dns.compared);
  const inconclusive = !!(incompleteWeb || (!tcp16Detected && !rstCount && !alertCount && !dropCount &&
    (!totalWeb && !tcp16Clean || partialWeb || otherFailWeb || incompleteTcp || incompleteDns)));
  const isClean = !inconclusive && failWeb === 0 && tcp16Detected === 0;

  let strategy = '';
  let altStrategies = [];
  let summaryTitle = '';
  let reason = '';
  let ipDrop = false;

  if(inconclusive){
    summaryTitle = t('Недостаточно данных');
    reason = t('Часть проверок не выполнена или дала неоднозначный результат.');
  } else if(isClean){
    const cur = (typeof currentStrategy !== 'undefined' && currentStrategy) ? currentStrategy : 'default';
    strategy = cur;
    altStrategies = cur === 'default' ? ['fake_tls_auto', 'alt4_mod'] : ['default', 'fake_tls_auto'];
    summaryTitle = t('Блокировок не обнаружено');
    reason = t('В завершённых проверках признаков блокировки нет.');
  } else if(tcp16Detected > 0){
    if(alertCount > 0 || rstCount > 0){
      strategy = 'fake_tls_auto_alt2';
      altStrategies = ['universal_v13', 'universal_v12', 'alt4_mod'];
      summaryTitle = t('Обнаружены TCP 16-20KB и фильтрация TLS');
      reason = t('DPI разрывает сессии после 16-20 КБ данных и блокирует ClientHello. Рекомендуется стратегия со сплитом пакетов и маскировкой перекрытиями (multisplit + seqovl / Universal V12).');
    } else {
      strategy = 'alt4_mod';
      altStrategies = ['universal_v13', 'universal_v12', 'fake_tls_auto_alt2'];
      summaryTitle = t('Обнаружен фильтр TCP 16-20KB');
      reason = t('Соединения к зарубежным CDN (Cloudflare/Hetzner) обрываются после 16-20 КБ данных. Рекомендуется сегментация TCP пакетов и наложение 4pda (Universal V12).');
    }
  } else if(alertCount > 0){
    strategy = 'fake_tls_auto';
    altStrategies = ['universal_v12', 'fake_tls_auto_alt'];
    summaryTitle = t('Обнаружена блокировка по SNI (TLS Alert)');
    reason = t('DPI перехватывает имя хоста в ClientHello и посылает TLS Alert. Рекомендуется стратегия с поддельным SNI и рандомизацией.');
  } else if(rstCount > 0){
    strategy = 'fake_tls_auto';
    altStrategies = ['anti_throttle', 'universal_v12'];
    summaryTitle = t('Обнаружен активный сброс (TLS RST)');
    reason = t('DPI инжектирует пакеты TCP RST и глушит сессии. Рекомендуется отправка фейкового ClientHello или Anti-Throttle (rst_flood).');
  } else if(dropCount > 0 && hasIpDrop && !hasSniFilter){
    ipDrop = true;
    summaryTitle = t('Обнаружена IP-блокировка (IP-дроп)');
    reason = t('Удалённый IP не отвечает даже при подстановке нейтрального SNI (контрольное соединение работает). Пакетные стратегии nfqws2 при адресной блокировке не помогают — используйте VPN или туннель.');
  } else if(dropCount > 0){
    strategy = 'alt11';
    altStrategies = ['anti_throttle', 'universal_v12'];
    summaryTitle = t('Обнаружен тихий сброс (Drop / Timeout)');
    reason = t('DPI молча отбрасывает пакеты без ответа. Рекомендуется стратегия с повышенным числом повторов (repeats=8) или Anti-Throttle.');
  }

  let dnsWarning = '';
  if(dnsHijacked) dnsWarning = t('Ответы DNS отличаются от эталона у {0} серверов.', dnsHijacked);
  else if(dns.cert || dns.mitm) dnsWarning = t('Не удалось подтвердить подлинность DNS-сервера.');
  else if(incompleteDns) dnsWarning = t('Проверка DNS неполная');

  return {
    strategy,
    altStrategies,
    inconclusive,
    title: summaryTitle,
    reason,
    dnsWarning,
    isClean,
    ipDrop,
    stats: { totalWeb, okWeb, failWeb, tcp16Detected, tcp16Clean, dnsHijacked, dnsUdpBlocked, dnsDotBlocked }
  };
}

/* The DNS tab diagnoses the resolver, not the DPI profile: there is nothing for
   a packet-level strategy to fix there, so it gets its own verdict and no
   strategy autoselection at all. */
function renderDnsVerdict(el){
  const rows = Object.values(dnsResults);
  const {subst, compared, udp, dot, filtered, doh, mitm, dohMitm, cert, noCa, missing, tlsOnly, dotMeasured, dotAnswered, dotSkipped} = dnsStats(rows);
  let title, reason, cls = 'warn';
  if(subst > 0){
    cls = 'err';
    title = t('Обнаружена подмена DNS');
    reason = t('Ответ отличается от эталона у {0} из {1} проверенных UDP-резолверов.', subst, compared);
  } else if(mitm > 0){
    cls = 'err';
    title = dohMitm ? t('Шифрованный DNS перехватывается') : t('DoT перехватывается');
    reason = t('Затронуто серверов: {0}', mitm);
  } else if(cert){
    title = t('Ошибка сертификата');
    reason = t('Не удалось проверить сертификаты серверов: {0}. Причина не установлена.', cert);
  } else if(udp || doh || dot){
    title = t('DNS отвечает с ограничениями');
    reason = t('Ошибки или неполные ответы. UDP — {0}, DoH — {1}, порт 853 — {2}.', udp, doh, dot);
  } else if(!compared && dotAnswered && !testIncomplete && !dotSkipped && !noCa && rows.every(r => r.udp === 'none')){
    cls = 'ok';
    title = t('Ответы DoT получены');
    reason = t('Получены три ответа с IPv4-адресами');
  } else if(!compared || missing || noCa || filtered || !dnsTruth?.measured || testIncomplete || dotSkipped || tlsOnly){
    title = t('Проверка DNS неполная');
    reason = t('Сравнено UDP-резолверов: {0}. Неполные результаты: {1}.', compared, missing);
  } else {
    cls = 'ok';
    title = t('Ответы DNS совпадают');
    reason = t('Ответы проверенных UDP-резолверов совпали с эталоном.');
  }
  let html = '<div class="subhead-row mt-0">' +
    '<span class="subhead plain">' + esc(t('Проверка DNS и перехват')) + '</span>' +
    '<span class="pill tonal badge ' + cls + '">' + esc(title) + '</span>' +
  '</div>' +
  '<div class="t-body-medium' + (cls === 'ok' ? '' : ' helper ' + cls) + '">' + esc(reason) + '</div>';
  if((udp || doh || dot) && (subst || mitm || cert)){
    html += '<div class="helper warn mt-sm">' +
      esc(t('Ошибки или неполные ответы. UDP — {0}, DoH — {1}, порт 853 — {2}.', udp, doh, dot)) + '</div>';
  }
  if(filtered > 0){
    html += '<div class="helper mt-sm">' + icon('info', 's16') + ' ' +
      esc(t('{0} серверов фильтруют по закону (НСДИ, MSK-IX) — это не перехват провайдера.', filtered)) + '</div>';
  }
  if(noCa > 0){
    html += '<div class="helper mt-sm">' + icon('info', 's16') + ' ' +
      esc(t('Серверы без проверки CA ({0}): системное хранилище не содержит нужный корень, из статистики сбоев исключены.', noCa)) + '</div>';
  }
  if(dotMeasured){
    html += '<div class="helper mt-sm">' + esc(t('Все три имени разрешены по DoT у {0} из {1} серверов.', dotAnswered, dotMeasured)) + '</div>';
  }
  if(dotSkipped){
    html += '<div class="helper warn mt-sm">' + esc(t('Нет результата DoT для {0} серверов. Проверьте доступность Java-помощника модуля.', dotSkipped)) + '</div>';
  }
  if(tlsOnly){
    html += '<div class="helper mt-sm">' + esc(t('На порту 853 проверено только TLS-соединение. Ответ DNS не измерялся.')) + '</div>';
  }
  if(dnsTruth && !dnsTruth.measured){
    html += '<div class="helper warn mt-sm">' + icon('warn', 's16') + ' ' +
      esc(dnsTruth.partial ? t('Эталон получен только для части имён.') : t('Эталон не измерен. Сравнение IP-адресов недоступно.')) + '</div>';
  }
  el.innerHTML = html;
  updateAddHostsBtn();
}

/* Test 4 answers one question — which name survives the filter on a blocked
   operator — so the verdict is the answer, not a strategy. Autoselection stays
   off here for the same reason it is off in the DNS tab: a found name is an
   input to a strategy, not a strategy. */
function renderWlVerdict(el){
  const rows = Object.keys(wlResults).map(k => wlResults[k]);
  const found = rows.filter(r => r.status === 'found');
  const banned = rows.filter(r => r.status === 'banned');
  const volume = rows.filter(r => r.status === 'volume');
  const blocked = wlSum ? wlSum.blocked : rows.filter(r => r.status !== 'clean').length;
  let title, reason, cls = 'ok';
  if(!wlSum || testIncomplete){
    cls = 'warn';
    title = t('Проверка не завершилась');
    reason = t('Результатов нет: перебор не дошёл до конца. Запустите проверку ещё раз.');
  } else if(blocked === 0){
    title = t('Заблокированных операторов нет');
    reason = t('Ни одна цель не оборвала передачу и не сбросила рукопожатие, поэтому подбирать белое имя не для чего.');
  } else if(found.length > 0){
    title = t('Белое имя найдено');
    reason = t('Фильтр пропускает эти имена: их можно указать в подделке ClientHello (--dpi-desync-fake-tls). Проверьте выбранное имя в тесте «Сайты».');
  } else if(volume.length > 0 && volume.length === rows.filter(r => r.status !== 'clean').length){
    cls = 'warn';
    title = t('Фильтр по объёму, а не по имени');
    reason = t('Все блокировки — обрыв передачи после 16–20 КБ. Подбор SNI тут не поможет: нужна сегментация TCP или обход по IP.');
  } else if(banned.length > 0){
    cls = 'warn';
    title = t('Перебор прерван баном');
    reason = t('{0} операторов перестали принимать соединения — это похоже на блокировку по частоте запросов. Подождите и повторите, начиная с другого оператора.', banned.length);
  } else {
    cls = 'warn';
    title = t('Ни одно имя не прошло');
    reason = t('Пул кандидатов исчерпан. Добавьте имена в lists/whitelist_sni.list и повторите проверку.');
  }
  let html = '<div class="subhead-row mt-0">' +
    '<span class="subhead plain">' + esc(t('Подбор белого SNI')) + '</span>' +
    '<span class="pill tonal badge">' + esc(title) + '</span>' +
  '</div>' +
  '<div class="t-body-medium">' + esc(reason) + '</div>';
  if(cls !== 'ok'){
    html += '<div class="helper ' + (cls === 'err' ? 'err' : 'warn') + ' mt-sm">' + icon('warn', 's16') + ' ' + esc(title) + '</div>';
  }
  el.innerHTML = html;
  updateAddHostsBtn();
}

function selectedRecommendation(){
  const tab = currentTestTab;
  if(['dns','tg','whitelist'].includes(tab)) return null;
  const web = tab === 'all' || (tab === 'web' && testResultTab !== 'ru') ||
    (tab === 'ru' && testResultTab === 'ru');
  const tcp = tab === 'all' || tab === 'tcp16';
  const rec = analyzeProbeResults(web ? webResults : {}, tcp ? tcp16Results : {},
    tab === 'all' ? dnsResults : {}, web ? tlsDiffResult : {});
  const unfinished = testRunning || testCancelled || testIncomplete;
  const partial = tab === 'all' && (Object.values(tgResults).some(r => r.status !== 'ok') ||
    (tgMedia && tgMedia.status !== 'ok') || (dnsTruth && !dnsTruth.measured) ||
    (testResultTab === 'all' && (!Object.keys(webResults).length || !Object.keys(tcp16Results).length ||
      !Object.keys(dnsResults).length || !Object.keys(tgResults).length)));
  if(!rec && tab !== testResultTab) return null;
  if(!rec || unfinished || (partial && rec.isClean)){
    return {inconclusive:true, title:unfinished ? t('Проверка не завершена') : t('Недостаточно данных'),
      reason:rec ? t('Часть проверок не выполнена или дала неоднозначный результат.') : t('Нет результатов измерений')};
  }
  return rec;
}

function telegramSummary(){
  const rows = Object.values(tgResults);
  const parts = [t('Доступно дата-центров TCP — {0} из {1}', rows.filter(r => r.status === 'ok').length, rows.length)];
  if(tgMedia) parts.push(t('Скорость медиа Telegram') + ' — ' +
    (tgMedia.status === 'ok' ? tgMedia.speed : tgMedia.status === 'skip' ? t('Пропущено') : t('Недоступно')));
  parts.push(t('Дата-центр для медиа') + ' — ' + (tgAffinity ? tgAffinity.name + ' (' + tgAffinity.latency + ')' : t('Не определён')));
  if(testIncomplete) parts.push(t('Проверка не завершена'));
  return parts.join(' · ');
}

function renderRecommendation(){
  const el = $('test-recommendation');
  if(!el) return;
  if(currentTestTab === 'whitelist'){
    if(!Object.keys(wlResults).length && !wlSum && testResultTab !== 'whitelist'){
      el.hidden = true;
      el.innerHTML = '';
      return;
    }
    el.hidden = false;
    renderWlVerdict(el);
    return;
  }
  if(currentTestTab === 'dns'){
    if(!Object.keys(dnsResults).length && testResultTab !== 'dns'){
      el.hidden = true;
      el.innerHTML = '';
      return;
    }
    el.hidden = false;
    renderDnsVerdict(el);
    return;
  }
  if(currentTestTab === 'tg'){
    el.hidden = !Object.keys(tgResults).length && !tgMedia && testResultTab !== 'tg';
    el.innerHTML = el.hidden ? '' : '<div class="t-body-medium">' + esc(telegramSummary()) + '</div>';
    return;
  }
  const rec = selectedRecommendation();
  if(!rec){
    el.hidden = true;
    el.innerHTML = '';
    return;
  }
  el.hidden = false;

  const cur = (typeof currentStrategy !== 'undefined' && currentStrategy) ? currentStrategy : 'default';
  const isCurrent = rec.strategy && cur === rec.strategy;
  const stratTitle = rec.strategy ? (typeof strategyName === 'function' ? strategyName(rec.strategy) : rec.strategy) : '';

  let html = '<div class="subhead-row mt-0">' +
    '<span class="subhead plain">' + esc(rec.inconclusive ? t('Результат проверки') : t('Автоподбор стратегии')) + '</span>' +
    '<span class="pill tonal badge">' + esc(rec.title) + '</span>' +
  '</div>' +
  '<div class="t-body-medium">' + esc(rec.reason) + '</div>';

  if(rec.dnsWarning){
    html += '<div class="helper err mt-sm">' + icon('warn', 's16') + ' ' + esc(rec.dnsWarning) + '</div>';
  }

  if(rec.inconclusive){
    el.innerHTML = html;
    return;
  }
  html += '<div class="row wrap gap-sm mt-md">';
  if(rec.strategy){
    html += '<button class="btn with-icon state ' + (isCurrent ? 'tonal' : '') + '" onclick="applyRecommendedStrategy(' + jsArg(rec.strategy) + ')"' + (isCurrent ? ' disabled' : '') + '>' +
      icon(isCurrent ? 'check' : 'tune', 's18') +
      '<span>' + (isCurrent ? esc(t('Стратегия «{0}» уже действует', stratTitle)) : esc(t('Применить «{0}»', stratTitle))) + '</span>' +
    '</button>';
  }

  if(rec.altStrategies && rec.altStrategies.length > 0){
    rec.altStrategies.forEach(altName => {
      const isAltCur = cur === altName;
      const altTitle = typeof strategyName === 'function' ? strategyName(altName) : altName;
      html += '<button class="btn tonal sm state" onclick="applyRecommendedStrategy(' + jsArg(altName) + ')"' + (isAltCur ? ' disabled' : '') + '>' +
        '<span>' + esc(isAltCur ? altTitle + ' (' + t('действует') + ')' : altTitle) + '</span>' +
      '</button>';
    });
  }

  html += '<button class="btn text sm with-icon state" onclick="startBenchFromRec()">' +
    icon('tune', 's16') +
    '<span>' + esc(t('Полный автоподбор по всем стратегиям')) + '</span>' +
  '</button>';

  html += '</div>';

  el.innerHTML = html;
  updateAddHostsBtn();
}

async function applyRecommendedStrategy(name){
  if(typeof applyStrategy === 'function'){
    await applyStrategy(name);
    renderRecommendation();
    if(typeof renderBenchBest === 'function' && typeof benchBestStrat !== 'undefined' && benchBestStrat){
      renderBenchBest(benchBestStrat.name, benchBestStrat.ok, benchBestStrat.total, benchBestStrat.avg_ms, benchBestStrat.best_yt, benchBestStrat.best_dc);
    }
  }
}

function renderQuicIndicator(){
  const el = $('test-quic-status');
  if(!el) return;
  const quicKeys = Object.keys(quicStatusResult || {});
  const tlsKeys = Object.keys(tlsDiffResult || {});
  if(!['all','web','ru'].includes(currentTestTab) || (!quicKeys.length && !tlsKeys.length && !discoveredGoogleVideoCdn)){
    el.hidden = true;
    el.innerHTML = '';
    return;
  }
  el.hidden = false;

  const failedQuic = quicKeys.some(k => quicStatusResult[k].verdict === 'failed');
  let hasBlockedQuic = false;
  let hasOkQuic = false;
  quicKeys.forEach(k => {
    if(quicStatusResult[k].verdict === 'blocked') hasBlockedQuic = true;
    if(quicStatusResult[k].verdict === 'ok') hasOkQuic = true;
  });

  let tlsDiffSummary = '';
  let isInfoTls = false;
  let hasIpDrop = false;
  tlsKeys.forEach(k => {
    const v = tlsDiffResult[k].verdict;
    if(v === 'ip_drop') hasIpDrop = true;
    if(v && v !== 'both_ok'){
      if(!hasIpDrop || v === 'ip_drop'){
        tlsDiffSummary = TLS_DIFF_TEXT[v] ? t(TLS_DIFF_TEXT[v]) : t(tlsDiffResult[k].desc);
        isInfoTls = (v === 'sni_case_bypass' || v === 'sni_filter');
      }
    }
  });

  const quicBadgeClass = hasBlockedQuic ? 'bad' : failedQuic ? 'warn' : (hasOkQuic ? 'ok' : 'info');
  const quicBadgeText = hasBlockedQuic
    ? t('QUIC глушится ТСПУ')
    : failedQuic ? (hasOkQuic ? t('QUIC доступен частично') : t('QUIC недоступен'))
    : hasOkQuic ? t('QUIC доступен') : testRunning ? t('QUIC проверяется') : t('QUIC не измерен');

  let descText = '';
  const avoidBlockQuic = discoveredGoogleVideoDelivery === 'sabr_quic' ||
    discoveredGoogleVideoDelivery === 'ok_h3' ||
    discoveredGoogleVideoDelivery === 'sni_blackhole';
  if(hasBlockedQuic){
    descText = avoidBlockQuic
      ? t('DPI глушит UDP/QUIC на части хостов, но видео доставки YouTube требует QUIC — не отключайте QUIC вслепую.')
      : t('DPI отбрасывает UDP/QUIC (HTTP/3) пакеты. Рекомендуется активировать «Блокировать QUIC» в настройках модуля для принудительного отката браузера на TCP TLS.');
  } else if(hasOkQuic && !failedQuic){
    descText = t(QUIC_STATUS_TEXT.ok);
  }

  let html = '<div class="subhead-row mt-0">' +
    '<span class="subhead plain">' + esc(t('Диагностика QUIC & TLS')) + '</span>' +
    '<span class="pill tonal badge ' + quicBadgeClass + '">' + esc(quicBadgeText) + '</span>' +
  '</div>';

  if(descText){
    html += '<div class="t-body-medium">' + esc(descText) + '</div>';
  }

  if(tlsDiffSummary){
    html += '<div class="helper ' + (isInfoTls ? 'info' : 'err') + ' mt-sm">' + icon(isInfoTls ? 'info' : 'warn', 's16') + ' ' + esc(tlsDiffSummary) + '</div>';
  }

  if(discoveredGoogleVideoCdn){
    html += '<div class="helper mt-sm">' + icon('play', 's16') + ' ' + esc(t('Региональный CDN YouTube / GoogleVideo: {0}', discoveredGoogleVideoCdn)) + '</div>';
    if(discoveredGoogleVideoOrigin && discoveredGoogleVideoOrigin.kind === 'isp_cache'){
      html += '<div class="helper warn mt-xs">' + icon('warn', 's16') + ' ' +
        esc(t('Кэш провайдера GGC ({0}) — может открываться без обхода и не показателен для сложных узлов Google', discoveredGoogleVideoOrigin.ip || '?')) + '</div>';
    } else if(discoveredGoogleVideoOrigin && discoveredGoogleVideoOrigin.kind === 'google' && discoveredGoogleVideoOrigin.ip){
      html += '<div class="helper info mt-xs">' + icon('info', 's16') + ' ' +
        esc(t('Собственный узел Google CDN ({0})', discoveredGoogleVideoOrigin.ip)) + '</div>';
    }
    if(discoveredGoogleVideoDelivery === 'ok'){
      html += '<div class="helper info mt-xs">' + icon('check', 's16') + ' ' +
        esc(t('Доставка видеопотока YouTube (Range GET): ОК')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'sabr_quic'){
      html += '<div class="helper info mt-xs">' + icon('check', 's16') + ' ' +
        esc(t('YouTube SABR переведён на QUIC (HTTP/3): ОК')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'ok_h3'){
      html += '<div class="helper info mt-xs">' + icon('check', 's16') + ' ' +
        esc(t('Доставка GoogleVideo по QUIC (HTTP/3): ОК')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'sabr_no_h3'){
      html += '<div class="helper info mt-xs">' + icon('info', 's16') + ' ' +
        esc(t('Видеопоток SABR-only (HTTP/3 не проверен: curl без --http3)')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'sni_blackhole'){
      html += '<div class="helper warn mt-xs">' + icon('warn', 's16') + ' ' +
        esc(t('GGC TLS-CH blackhole: TCP TLS видео режется по SNI — оставьте QUIC включённым')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'degraded'){
      html += '<div class="helper warn mt-xs">' + icon('warn', 's16') + ' ' +
        esc(t('Транспорт GoogleVideo доступен, но медиапоток YouTube не отдан (degraded)')) + '</div>';
    } else if(discoveredGoogleVideoDelivery === 'fail'){
      html += '<div class="helper err mt-xs">' + icon('warn', 's16') + ' ' +
        esc(t('Медиапоток и транспорт GoogleVideo недоступны')) + '</div>';
    }
    if(discoveredGoogleVideoPool && discoveredGoogleVideoPool.tlsSummary){
      html += '<div class="helper mt-xs">' + icon('globe', 's16') + ' ' +
        esc(t('Пул узлов GGC: TLS {0} · HTTP/80 {1}', discoveredGoogleVideoPool.tlsSummary, discoveredGoogleVideoPool.httpSummary)) + '</div>';
    }
  }

  el.innerHTML = html;
  updateAddHostsBtn();
}

function copyTestReport(){
  let rep = '### DPI Detector (nfqws2-android)\n\n';
  if(netInfoData){
    rep += `**${t('Сеть')}:** IP: ${netInfoData.ip || '—'} (${netInfoData.loc || '—'}), ${t('Провайдер: {0}', (netInfoData.isp || '—') + ' (' + (netInfoData.asn || '—') + ')')}\n`;
    rep += `**${t('Обход')}:** ${netInfoData.status === 'running' ? t('Активен') : netInfoData.status === 'stopped' ? t('Остановлен') : '—'}, ${t('Стратегия')}: ${netInfoData.strategy || '—'}, DNS: ${netInfoData.dns || '—'}\n\n`;
  }
  if(testIncomplete || testRunning || testCancelled) rep += t('Проверка не завершена') + '\n\n';
  const rec = selectedRecommendation();
  if(rec){
    rep += '#### ' + (rec.inconclusive ? t('Результат проверки') : t('Анализ и автоподбор стратегии')) + ':\n';
    rep += `- ${t('Вердикт')}: ${rec.title}\n`;
    if(rec.strategy) rep += `- ${t('Рекомендованная стратегия')}: ${rec.strategy}\n`;
    rep += `- ${t('Обоснование')}: ${rec.reason}\n`;
    if(rec.dnsWarning) rep += `- DNS: ${rec.dnsWarning}\n`;
    rep += '\n';
  }
  if(Object.keys(webResults).length > 0){
    rep += `#### ${t('Сайты и сервисы')}:\n`;
    for(const k of Object.keys(webResults)){
      const item = webResults[k];
      const {ok, total, skipped} = webCounts(item.list);
      const fails = [...new Set(item.list.filter(x => !x.ok && !x.skip).map(x => t(PROBE_REASON[x.reason] || PROBE_REASON.other)))];
      if(skipped) fails.push(t('Пропущено') + ' ' + skipped);
      if(!total || item.list.length < item.expected) fails.push(t('Проверка не завершена'));
      rep += `- ${item.host}: ${ok.length}/${total}` + (ok.length ? ` (${Math.round(ok.reduce((a,x)=>a+x.ms,0)/ok.length)} ${t('мс')})` : '') + (fails.length ? ` [${fails.join(', ')}]` : '') + '\n';
    }
    rep += '\n';
  }
  if(Object.keys(tcp16Results).length > 0){
    rep += `#### ${t('Блокировки TCP 16-20KB')}:\n`;
    for(const k of Object.keys(tcp16Results)){
      const it = tcp16Results[k];
      const result = it.status === 'clean' ? 'OK (' + it.detail + ')' :
        it.status === 'detected' ? t('Блок @ {0}', it.detail) :
        it.status === 'inconclusive' ? t('Неполное измерение TCP16') :
        it.status === 'early' ? t('Обрыв @ {0}', it.detail) :
        it.status === 'tls' ? t('TLS-сбой') : t('Недоступен');
      rep += `- ${it.provider} (${it.ip}): ${result}\n`;
    }
    rep += '\n';
  }
  if(Object.keys(wlResults).length > 0){
    rep += `#### ${t('Подбор белого SNI')}:\n`;
    const wlText = st => st === 'found' ? t('Найдено')
      : (st === 'clean' ? t('Чисто')
      : (st === 'volume' ? t('Объём') : (st === 'banned' ? t('Бан') : t('Нет'))));
    for(const k of Object.keys(wlResults)){
      const it = wlResults[k];
      rep += `- ${it.as}: ${wlText(it.status)}` + (it.detail ? ` (${it.detail})` : '') + '\n';
    }
    if(wlSum) rep += `- ${t('Заблокировано {0} из {1}; имя подошло для {2}', wlSum.blocked, wlSum.total, wlSum.ok)}\n`;
    rep += '\n';
  }
  if(Object.keys(tgResults).length || tgMedia || tgAffinity){
    rep += '#### Telegram\n' + telegramSummary() + '\n';
    for(const dc of Object.values(tgResults)){
      const tcp = dc.status === 'ok' ? dc.detail + ' ' + t('мс') : t('Соединение не подтверждено');
      rep += `- ${dc.name}${dc.ip ? ' (' + dc.ip + ')' : ''} TCP — ${tcp}\n`;
    }
    rep += '\n';
  }
  if(Object.keys(dnsResults).length > 0){
    rep += `#### ${t('DNS и перехват')}:\n`;
    if(dnsTruth && !dnsTruth.measured) rep += (dnsTruth.partial ? t('Эталон получен только для части имён.') :
      t('Эталон не измерен. Сравнение IP-адресов недоступно.')) + '\n';
    for(const k of Object.keys(dnsResults)){
      const it = dnsResults[k];
      const fields = [dnsTransportText(it.udp, it.doh, it.dot)];
      if(it.counts) fields.push(dnsCountsText(it.counts));
      if(DNS_SUBSTITUTED.includes(it.subst)) fields.push(t('Подмена') + ' — ' + it.detail);
      else if(it.subst === 'filtered') fields.push(t('ФИЛЬТР') + ' — ' + it.detail);
      else if(it.subst === 'timeout') fields.push(it.detail || t('Недостаточно данных'));
      else if(it.udp !== 'none') fields.push(it.subst === 'ok' && it.udp === 'ok' ?
        t('Подмена') + ' — ' + t('НЕТ') : t('Недостаточно данных'));
      rep += `- ${it.name}${it.ip && it.ip !== '-' ? ' (' + it.ip + ')' : ''}: ${fields.join(', ')}\n`;
      for(const line of dotDetails(it.replies)) rep += '  - DoT ' + line + '\n';
    }
    rep += '\n';
  }
  if(discoveredGoogleVideoCdn || (quicStatusResult && Object.keys(quicStatusResult).length > 0) || (tlsDiffResult && Object.keys(tlsDiffResult).length > 0)){
    rep += `#### ${t('QUIC и региональные CDN')}:\n`;
    if(discoveredGoogleVideoCdn){
      const origTxt = discoveredGoogleVideoOrigin && discoveredGoogleVideoOrigin.kind && discoveredGoogleVideoOrigin.kind !== 'unknown'
        ? ` (${discoveredGoogleVideoOrigin.kind}${discoveredGoogleVideoOrigin.ip ? ' · ' + discoveredGoogleVideoOrigin.ip : ''})`
        : '';
      rep += `- YouTube / GoogleVideo CDN: ${discoveredGoogleVideoCdn}${origTxt}\n`;
      if(discoveredGoogleVideoDelivery) rep += `- YouTube Video Delivery: ${discoveredGoogleVideoDelivery}\n`;
      if(discoveredGoogleVideoPool && discoveredGoogleVideoPool.tlsSummary) rep += `- GoogleVideo Pool: TLS ${discoveredGoogleVideoPool.tlsSummary}, HTTP ${discoveredGoogleVideoPool.httpSummary}\n`;
    }
    if(quicStatusResult){
      for(const h of Object.keys(quicStatusResult)){
        const qItem = quicStatusResult[h];
        const qText = QUIC_STATUS_TEXT[qItem.verdict] ? t(QUIC_STATUS_TEXT[qItem.verdict]) : t(qItem.desc || '');
        rep += `- QUIC ${h}: ${qItem.verdict} (${qText})\n`;
      }
    }
    if(tlsDiffResult){
      for(const h of Object.keys(tlsDiffResult)){
        const tItem = tlsDiffResult[h];
        const tText = TLS_DIFF_TEXT[tItem.verdict] ? t(TLS_DIFF_TEXT[tItem.verdict]) : t(tItem.desc || '');
        rep += `- TLS Diff ${h}: ${tItem.verdict} (${tText})\n`;
      }
    }
    rep += '\n';
  }

  copyText(rep, t('Отчёт скопирован в буфер обмена'), t('Не удалось скопировать: выделите текст вручную'));
}

/* ══ Single domain test ══════════════════════════════════════════════════
   Parses domain-check MODE / LIST / IP / R / done output. */
const DC_ROLE = {
  host: 'список обхода', auto: 'автообучение', exclude: 'исключения',
  ipset: 'IP-список обхода', 'ipset-exclude': 'IP-исключения', idle: 'не подключён к текущей стратегии'
};
let dcRunning = false;
let dcPageHosts = [];
let dcPageHostsRunning = false;
async function runDomainCheck(){
  const q = $('dc-q').value.trim();
  if(!q || dcRunning) return;
  if(dcStabRunning) await dcStopStability();
  dcRunning = true;
  $('dc-go').disabled = true;
  $('dc-q').blur();
  dcPageHosts = [];
  dcPageHostsRunning = false;
  dcStabState = null;
  if($('dc-stab-box')){ $('dc-stab-box').hidden = true; $('dc-stab-box').innerHTML = ''; }
  if($('dc-hosts-box')){ $('dc-hosts-box').hidden = true; $('dc-hosts-box').innerHTML = ''; }
  const st = {mode: '', lists: [], ip: '', fakeIp: '', realIp: '', dnsPoison: '', disc: '', asset: null, tries: [], keep: ''};
  let paintRaf = 0;
  const paint = done => {
    if(done){
      if(paintRaf){ _dcCaf(paintRaf); paintRaf = 0; }
      setHTML('dc-res', dcRender(q, st, true), false);
      return;
    }
    if(!paintRaf){
      paintRaf = _dcRaf(() => { paintRaf = 0; setHTML('dc-res', dcRender(q, st, false), false); });
    }
  };
  setHTML('dc-res', dcRender(q, st, false), false);
  const r = await ctlx(['domain-check', q], 60000, line => {
    const p = line.split('\t');
    if(p[0] === 'MODE') st.mode = p[1];
    else if(p[0] === 'LIST') st.lists.push({file: p[1], role: p[2], entry: p[3]});
    else if(p[0] === 'IP') st.ip = p[1];
    else if(p[0] === 'FAKE_IP') st.fakeIp = p[1];
    else if(p[0] === 'REAL_IP') st.realIp = p[1];
    else if(p[0] === 'DNS_POISON') st.dnsPoison = p[1];
    else if(p[0] === 'DISC') st.disc = p[1];
    else if(p[0] === 'ASSET') st.asset = { status: p[1], path: p[2] || '', bytes: +(p[3] || 0) };
    else if(p[0] === 'R'){ const [ok, v] = (p[2] || '').split(' '); st.tries.push({ok: ok === 'ok', v}); }
    else if(p[0] === 'K') st.keep = p[1];
    else return;
    paint(false);
  });
  dcRunning = false;
  $('dc-go').disabled = false;
  if(paintRaf){ _dcCaf(paintRaf); paintRaf = 0; }
  if(r.code){ setHTML('dc-res', banner('danger', 'error', errText(r, 'Не удалось проверить домен')), false); return; }
  paint(true);
}
function dcVerdict(st){
  const has = role => st.lists.some(l => l.role === role);
  if(has('exclude') || has('ipset-exclude')) return ['warn', 'warn', t('В исключениях: обход к этому домену не применяется')];
  if(has('host') || has('auto') || has('ipset')) return ['ok', 'check', t('Под обходом')];
  if(st.mode === 'all') return ['ok', 'check', t('Под обходом: режим «все сайты, кроме исключений»')];
  return ['warn', 'info', t('Не под обходом: домена нет в списках, которые использует текущая стратегия')];
}
function dcRender(q, st, done){
  const out = [];
  if(st.mode){
    const [kind, ic, text] = dcVerdict(st);
    out.push(banner(kind === 'ok' ? '' : 'warn', ic, text));
    if(!S.running) out.push(banner('', 'info', t('Служба остановлена — сейчас обход не работает ни для каких доменов.')));
  }
  const rows = [];
  if(st.mode) rows.push(dcRow('list', t('Списки'), st.lists.length
    ? st.lists.map(l => l.file + ' — ' + l.entry + ' (' + t(DC_ROLE[l.role] || l.role) + ')').join('\n')
    : t('Ни в одном списке')));
  if(st.ip) rows.push(dcRow('globe', t('IP-адрес'), st.ip));
  if(st.fakeIp) rows.push(dcRow('warn', t('Fake-IP DNS (VPN/Clash)'), t('Системный DNS вернул синтетический адрес {0} (198.18.0.0/15) — диагностика DPI может быть искажена перехватом VPN', st.fakeIp), 'warn'));
  if(st.dnsPoison) rows.push(dcRow('warn', t('Блокировка DNS (NXDOMAIN/отказ)'), t('Системный DNS не разрешил домен, но через DoH получен IP {0} — вероятна блокировка или подмена у провайдера', st.dnsPoison), 'bad'));
  if(st.realIp) rows.push(dcRow('globe', t('Реальный IP (DoH)'), t('{0} (системный DNS вернул {1})', st.realIp, st.ip || '—')));
  const n = st.tries.length, ok = st.tries.filter(x => x.ok);
  if(n || !done){
    let sub;
    if(!n) sub = t('Проверяю…');
    else if(ok.length) sub = t('Открылся {0} из {1}, ~{2} мс', ok.length, n, Math.round(ok.reduce((a, x) => a + (+x.v || 0), 0) / ok.length));
    else sub = t('Не открылся: {0}', [...new Set(st.tries.map(x => t(PROBE_REASON[x.v] || PROBE_REASON.other)))].join(', '));
    rows.push(dcRow('test', t('Доступность через обход'), sub, n && !done ? '' : (n ? (ok.length === n ? 'ok' : ok.length ? 'warn' : 'bad') : '')));
  } else if(done) rows.push(dcRow('test', t('Доступность через обход'), t('Нет curl или wget — открыть сайт с устройства нечем')));
  if(st.disc === 'ip_drop'){
    rows.push(dcRow('warn', t('Дискриминатор маршрута'), t('IP-блокировка: сервер не отвечает даже с нейтральным SNI — стратегии nfqws2 здесь бессильны, нужен VPN/туннель'), 'bad'));
  } else if(st.disc === 'sni_filter'){
    rows.push(dcRow('shield', t('Дискриминатор маршрута'), t('SNI-фильтр: канал к IP открыт, обход стратегиями nfqws2 применим'), 'ok'));
  }
  if(st.asset){
    const kb = Math.max(1, Math.round((st.asset.bytes || 0) / 1024));
    if(st.asset.status === 'freeze' || st.asset.status === 'late_freeze' || st.asset.status === 'cutoff'){
      rows.push(dcRow('warn', t('SPA-ассет обрывается ({0} КБ)', kb),
        t('Главная страница открывается, но загрузка {0} оборвалась после {1} КБ (ТСПУ-фильтр по объёму)', st.asset.path || '/', kb), 'bad'));
    } else if(st.asset.status === 'ok'){
      rows.push(dcRow('check', t('SPA-ассет догружен'), t('{0} ({1} КБ)', st.asset.path || '/', kb), 'ok'));
    }
  }
  // Second request over same keep-alive connection (browser/app behavior)
  if(st.keep === 'ok') rows.push(dcRow('refresh', t('Повторный запрос'), t('Проходит по тому же соединению'), 'ok'));
  else if(st.keep === 'stall') rows.push(dcRow('refresh', t('Повторный запрос'),
    t('Зависает: первый запрос отвечает, следующий по тому же соединению — нет. Соединение замораживается после первого обмена — приложения покажут ошибку со второго запроса'), 'bad'));
  else if(n === 3 && ok.length && !done) rows.push(dcRow('refresh', t('Повторный запрос'), t('Проверяю…')));
  if(rows.length) out.push('<div class="list">' + rows.join('') + '</div>');
  if(done && st.mode){
    const acts = [];
    if(!st.lists.some(l => l.role === 'host'))
      acts.push('<button class="btn tonal with-icon state" onclick="dcAddUser(' + jsArg(q) + ')">' + icon('add', 's18') + '<span>' + esc(t('Добавить в user.list')) + '</span></button>');
    if(st.lists.length)
      acts.push('<button class="btn text state" aria-haspopup="menu" onclick="dcPickList(this)">' + esc(t('Открыть список')) + '</button>');
    acts.push('<button class="btn tonal with-icon state" id="dc-stab-btn" onclick="dcToggleStability(' + jsArg(q) + ')">' + icon('test', 's18') + '<span>' + esc(t('Проба стабильности (30 с)')) + '</span></button>');
    acts.push('<button class="btn text with-icon state" onclick="dcDiscoverPageHosts(' + jsArg(q) + ')">' + icon('globe', 's18') + '<span>' + esc(t('Ресурсы страницы')) + '</span></button>');
    dcLast = st;
    if(acts.length) out.push('<div class="row wrap gap-sm">' + acts.join('') + '</div>');
  }
  return out.join('');
}

let dcStabRunning = false;
let dcStabToken = 0;
let dcStabState = null;
let dcStabRaf = 0;
const _dcRaf = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : cb => setTimeout(cb, 0);
const _dcCaf = typeof cancelAnimationFrame === 'function' ? cancelAnimationFrame : clearTimeout;

function dcScheduleStabilityRender(immediate){
  if(immediate){
    if(dcStabRaf){ _dcCaf(dcStabRaf); dcStabRaf = 0; }
    dcRenderStability();
    return;
  }
  if(!dcStabRaf){
    dcStabRaf = _dcRaf(() => { dcStabRaf = 0; dcRenderStability(); });
  }
}

function parseStabilityLine(st, line){
  if(!st || !line) return;
  const p = line.split('\t');
  if(p[0] === 'STAB_START'){
    st.domain = p[1] || st.domain;
    st.duration = +p[2] || st.duration || 30;
    st.svc = p[3] || '';
  } else if(p[0] === 'STAB_TICK'){
    const sec = +p[1] || (st.ticks + 1);
    const isOk = p[2] === 'ok';
    st.ticks = sec;
    if(isOk) st.ok++;
    else {
      st.fail++;
      if(!st.firstFail) st.firstFail = sec;
    }
  } else if(p[0] === 'STAB_WIN'){
    st.windows.push({ label: p[1], ok: +p[2] || 0, fail: +p[3] || 0 });
  } else if(p[0] === 'STAB_DONE'){
    st.done = true;
    st.verdict = p[1] || 'clean';
    st.ok = +p[2] || st.ok;
    st.fail = +p[3] || st.fail;
    st.firstFail = +p[4] || st.firstFail;
  }
}

async function dcStopStability(){
  if(!dcStabRunning) return;
  dcStabRunning = false;
  dcStabToken++;
  await ctlx(['probe-cancel']);
  if(dcStabState){
    dcStabState.stopped = true;
    dcStabState.done = true;
    dcScheduleStabilityRender(true);
  }
  const btn = $('dc-stab-btn');
  if(btn){
    btn.classList.remove('danger');
    btn.classList.add('tonal');
    btn.innerHTML = icon('test', 's18') + '<span>' + esc(t('Проба стабильности (30 с)')) + '</span>';
  }
}

async function dcToggleStability(q){
  if(dcStabRunning){
    await dcStopStability();
    return;
  }
  const dom = cleanDomainInput(q || ($('dc-q') ? $('dc-q').value : ''));
  if(!dom) return;
  dcStabRunning = true;
  const tok = ++dcStabToken;
  dcStabState = { domain: dom, duration: 30, svc: S.running ? 'running' : 'stopped', ticks: 0, ok: 0, fail: 0, firstFail: 0, windows: [], verdict: '', done: false, stopped: false };
  const btn = $('dc-stab-btn');
  if(btn){
    btn.classList.remove('tonal');
    btn.classList.add('danger');
    btn.innerHTML = icon('stop', 's18') + '<span>' + esc(t('Остановить')) + '</span>';
  }
  dcRenderStability();

  try {
    await ctlx(['probe-stability', dom, '30'], 180000, line => {
      if(tok !== dcStabToken || !dcStabState) return;
      parseStabilityLine(dcStabState, line);
      dcScheduleStabilityRender(dcStabState.done);
    });
  } finally {
    if(tok === dcStabToken){
      dcStabRunning = false;
      if(dcStabState && !dcStabState.done){
        dcStabState.done = true;
        if(!dcStabState.verdict) dcStabState.verdict = dcStabState.fail === 0 ? 'clean' : (dcStabState.firstFail >= 10 && dcStabState.ok > 0 ? 'adaptive' : 'immediate_fail');
      }
      const b2 = $('dc-stab-btn');
      if(b2){
        b2.classList.remove('danger');
        b2.classList.add('tonal');
        b2.innerHTML = icon('test', 's18') + '<span>' + esc(t('Проба стабильности (30 с)')) + '</span>';
      }
      dcScheduleStabilityRender(true);
    }
  }
}

function dcRenderStability(){
  const el = $('dc-stab-box');
  if(!el || !dcStabState){
    if(el){ el.hidden = true; el.innerHTML = ''; }
    return;
  }
  const st = dcStabState;
  el.hidden = false;

  let badgeClass = 'info';
  let badgeText = t('{0}/{1} с', st.ticks, st.duration);
  let descText = '';
  if(st.stopped){
    badgeClass = 'warn';
    badgeText = t('Остановлено');
    descText = t('Проверка стабильности прервана ({0}/{1} проверок).', st.ok, st.ok + st.fail);
  } else if(!st.done){
    badgeClass = 'info';
    badgeText = t('{0}/{1} с', st.ticks, st.duration);
    descText = st.svc === 'running'
      ? t('Измеряем устойчивость канала при активном обходе: {0} ОК, {1} сбоев.', st.ok, st.fail)
      : t('Измеряем устойчивость прямого канала (обход остановлен): {0} ОК, {1} сбоев.', st.ok, st.fail);
  } else if(st.verdict === 'no_tool'){
    badgeClass = 'warn';
    badgeText = t('Недоступно');
    descText = t('На устройстве нет curl или wget для выполнения пробы стабильности.');
  } else if(st.verdict === 'clean'){
    badgeClass = 'ok';
    badgeText = t('Стабильно ({0}/{1})', st.ok, st.ok + st.fail);
    descText = t('Все соединения прошли — признаков адаптивной деградации не обнаружено.');
  } else if(st.verdict === 'adaptive'){
    badgeClass = 'warn';
    badgeText = t('Адаптивный ТСПУ');
    descText = t('Первые секунды соединения проходили, затем начались отказы (с {0}-й с). Рекомендуются стратегии с circular и payload=all.', st.firstFail);
  } else {
    badgeClass = 'bad';
    badgeText = t('Сбой ({0}/{1})', st.ok, st.ok + st.fail);
    descText = t('Отказы начались с {0}-й секунды — текущая стратегия не подходит или домен заблокирован жёстко.', st.firstFail || 1);
  }

  let html = '<div class="card outlined">' +
    '<div class="subhead-row mt-0">' +
      '<span class="subhead plain">' + esc(t('Проба стабильности')) + ' · <span class="li-mono">' + esc(st.domain) + '</span></span>' +
      '<span class="pill tonal badge ' + badgeClass + '">' +
        (!st.done && !st.stopped ? '<span class="spinner xs mr-xs"></span>' : '') +
        esc(badgeText) +
      '</span>' +
    '</div>' +
    '<div class="t-body-medium">' + esc(descText) + '</div>';

  if(st.windows && st.windows.length){
    html += '<div class="chips mt-md">' +
      st.windows.map(w => {
        const wCls = w.fail === 0 ? 'ok' : (w.ok > 0 ? 'warn' : 'bad');
        return '<span class="pill tonal ' + wCls + '">' + esc(t('{0}с: {1}/{2}', w.label, w.ok, w.ok + w.fail)) + '</span>';
      }).join('') +
    '</div>';
  }

  if(st.done && !st.stopped && st.verdict === 'adaptive'){
    html += '<div class="row wrap gap-sm mt-md">' +
      '<button type="button" class="btn tonal sm with-icon state" onclick="dcOpenAdaptiveBench()">' +
        icon('tune', 's16') + '<span>' + esc(t('Выбрать адаптивные стратегии для теста')) + '</span>' +
      '</button>' +
    '</div>';
  }

  html += '</div>';
  el.innerHTML = html;
  updateAddHostsBtn();
}

function dcOpenAdaptiveBench(){
  if(typeof getAvailableBenchNames === 'function' && typeof saveBenchSelection === 'function'){
    const avail = getAvailableBenchNames();
    const adaptivePool = ['smart', 'circular', 'circular1', 'MartinBacker', 'Uvvi2', 'eduncey', 'exp5', 'youtube_ws', 'youtube_ws2'];
    const picked = avail.filter(n => adaptivePool.includes(n));
    if(picked.length){
      saveBenchSelection(picked);
      if(typeof renderBenchSelectSummary === 'function') renderBenchSelectSummary();
    }
  }
  const wasBench = typeof currentPage !== 'undefined' && currentPage === 'bench';
  if(typeof selectBenchTab === 'function') selectBenchTab('strategies');
  navigate('bench');
  setTimeout(() => {
    const el = $('bench-block');
    if(el) el.scrollIntoView({ behavior: 'smooth' });
  }, wasBench ? 0 : 150);
}
function dcRow(ic, title, sub, status){
  const sic = {ok: 'check', warn: 'warn', bad: 'error'}[status];
  const st = sic ? '<span class="status ' + status + '">' + icon(sic, 's16') + '</span>' : '';
  return '<div class="list-item two-line">' +
    '<span class="li-icon plain">' + icon(ic, 's24') + '</span>' +
    '<span class="li-text"><span class="li-primary">' + esc(title) + '</span>' +
      '<span class="li-secondary selectable-pre">' + esc(sub) + '</span></span>' + st + '</div>';
}
async function dcAddUser(q){
  const r = await withBusy(['add-domain', q]);
  if(r.code){ toast(errText(r, 'Не удалось добавить')); return; }
  // ctl response is localized; UI formats its own string
  toast(t('Добавлено: {0}', (r.out || '').trim().split(': ').pop() || q));
  runDomainCheck();
}

async function dcDiscoverPageHosts(domain){
  if(!domain || dcPageHostsRunning) return;
  const el = $('dc-hosts-box');
  if(!el) return;
  dcPageHostsRunning = true;
  dcPageHosts = [];
  el.hidden = false;
  el.innerHTML = '<div class="list-item"><span class="spinner"></span>' +
    '<span class="li-text"><span class="li-primary">' + esc(t('Поиск внешних ресурсов…')) + '</span>' +
    '<span class="li-secondary">' + esc(domain) + '</span></span></div>';

  let hostsRaf = 0;
  const paintHosts = done => {
    if(done){
      if(hostsRaf){ _dcCaf(hostsRaf); hostsRaf = 0; }
      renderPageHostsList(domain, true);
      return;
    }
    if(!hostsRaf){
      hostsRaf = _dcRaf(() => { hostsRaf = 0; renderPageHostsList(domain, false); });
    }
  };
  const onLine = l => {
    const p = l.split('\t');
    if(p[0] === 'PAGE_HOST'){
      const host = p[1], st = p[2], ms = p[3];
      dcPageHosts.push({ host, st, ms, checked: (st === 'blocked') });
      paintHosts(false);
    } else if(p[0] === 'PAGE_HOSTS_DONE'){
      paintHosts(true);
    }
  };

  try {
    await ctlx(['page-hosts', domain], 60000, onLine);
  } finally {
    dcPageHostsRunning = false;
    paintHosts(true);
  }
}

function renderPageHostsList(domain, done){
  const el = $('dc-hosts-box');
  if(!el) return;
  if(!dcPageHosts.length && done){
    el.innerHTML = '<div class="list-item"><span class="li-text"><span class="li-secondary">' +
      esc(t('Внешние ресурсы не найдены или страница недоступна')) + '</span></span></div>';
    return;
  }

  let html = '<div class="subhead-row mt-lg">' +
    '<span class="subhead plain">' + esc(t('Ресурсы страницы ({0})', dcPageHosts.length)) + '</span>' +
    (done ? '' : '<span class="spinner sm"></span>') +
  '</div>';

  html += '<div class="list">';
  dcPageHosts.forEach((it, idx) => {
    const isBlocked = it.st === 'blocked';
    const stBadge = isBlocked
      ? '<span class="pill compact bad">' + esc(t('Блок')) + '</span>'
      : '<span class="pill compact ok">OK · ' + esc(it.ms) + ' ' + esc(t('мс')) + '</span>';

    html += '<label class="list-item two-line clickable">' +
      '<input type="checkbox" class="checkbox" id="ph-cb-' + idx + '" ' + (it.checked ? 'checked' : '') +
        ' onchange="dcPageHosts[' + idx + '].checked = this.checked; updateAddHostsBtn()">' +
      '<span class="li-text ml-sm">' +
        '<span class="li-primary truncate">' + esc(it.host) + '</span>' +
        '<span class="li-secondary">' + stBadge + '</span>' +
      '</span>' +
    '</label>';
  });
  html += '</div>';

  if(done && dcPageHosts.length){
    html += '<div class="row mt-sm gap-sm">' +
      '<button class="btn tonal with-icon state" id="dc-add-hosts-btn" onclick="dcAddSelectedHosts()">' +
        icon('add', 's18') +
        '<span>' + esc(t('Добавить выбранные в user.list')) + '</span>' +
      '</button>' +
    '</div>';
  }

  el.innerHTML = html;
  updateAddHostsBtn();
}

function updateAddHostsBtn(){
  const btn = $('dc-add-hosts-btn');
  if(!btn) return;
  const any = dcPageHosts.some(it => it.checked);
  btn.disabled = !any;
}

async function dcAddSelectedHosts(){
  const selected = dcPageHosts.filter(it => it.checked).map(it => it.host);
  if(!selected.length) return;
  const r = await withBusy(['add-domain', ...selected]);
  if(r.code){ toast(errText(r, 'Не удалось добавить')); return; }
  toast(t('Добавлено в user.list ({0})', selected.length));
  dcPageHosts.forEach(it => { if(selected.includes(it.host)) it.checked = false; });
  renderPageHostsList($('dc-q') ? $('dc-q').value.trim() : '', true);
}
/* Open list matching the domain and jump to entry */
let dcLast = null;
function dcPickList(anchor){
  const lists = dcLast ? dcLast.lists : [];
  if(lists.length === 1) return dcOpenList(lists[0].file, lists[0].entry);
  openMenu(anchor, lists.map(l => ({label: l.file, sub: l.entry, icon: 'list', onClick: () => dcOpenList(l.file, l.entry)})));
}
async function dcOpenList(file, entry){
  openSlideEditor('list', file.replace(/\.list$/, ''));
  const o = editorCtx;
  if(!o) return;
  for(let i = 0; i < 300 && editorCtx === o && o.loading; i++) await new Promise(r => setTimeout(r, 100));
  if(editorCtx !== o || o.loading) return;
  openEditorSearch();
  const inp = $('editor-search-input');
  if(inp){
    inp.value = entry;
    onEditorSearchInput();
  }
}
