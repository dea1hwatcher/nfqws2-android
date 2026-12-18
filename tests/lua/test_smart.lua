-- Тест оркестратора умного режима (lua/zapret-smart.lua). Запускается внутри
-- самого nfqws2: --intercept=0 --lua-init=@zapret-lib.lua ... @test_smart.lua.
-- Пакеты — поддельные таблицы desync, часы — подменные, каталог — из
-- SMART_TEST_HOME, таблица TCP-соединений — свой файл вместо /proc/net/tcp.

local HOME = SMART_TEST_HOME
local clock = 1000000
os.time = function() return clock end
-- фильтры диапазонов и отсечки здесь не проверяем; таймер наблюдателя зовём сами
pos_check_range = function() return true end
cutoff_shim_check = function() return false end
timer_set = nil
-- адрес сервера у всех поддельных соединений — один (как в tcpline), если не задан
host_ip = function(d) return d.track.ip or "104.244.42.1" end
SMART.proc = { HOME .. "/tcp" }

local failed, total = 0, 0
local function check(cond, name)
	total = total + 1
	if cond then io.write("   ok   ", name, "\n")
	else failed = failed + 1; io.write("   FAIL ", name, "\n") end
end
local function section(s) io.write("\n== ", s, "\n") end
local function writefile(p, s) local f = io.open(p, "w"); f:write(s); f:close() end
local function readall(p) local f = io.open(p, "r"); if not f then return nil end; local s = f:read("*a"); f:close(); return s end

local called = {}
function tf(ctx, desync) called[#called + 1] = desync.arg.strategy or "always"; return VERDICT_PASS end

local N = 4 -- варианты 1..4, 4 — «без обхода»
local function plan()
	local p = {}
	for s = 1, N do
		p[#p + 1] = { func = "tf", func_instance = "tf_" .. s, arg = { strategy = tostring(s) }, payload_filter = "all", range = {} }
	end
	p[#p + 1] = { func = "tf", func_instance = "tf_always", arg = {}, payload_filter = "all", range = {} }
	return p
end

local port = 40000
local function conn(host)
	port = port + 1
	return { hostname = host, lua_state = {}, port = port,
		pos = { direct = { pcounter = 1, tcp = { rseq = 1, pos = 100, uppos_prev = 0 } }, reverse = {} } }
end
-- один пакет соединения через smart; вернёт вариант, что применился
local function packet(track, opts)
	opts = opts or {}
	called = {}
	local tcp = track.pos.direct.tcp
	if opts.retrans then tcp.uppos_prev, tcp.pos = 200, 100 else tcp.uppos_prev, tcp.pos = 0, 100 end
	tcp.rseq = opts.seq or 1
	if opts.incoming then tcp.pos = (opts.seq or 1) + (opts.len or 1400) end
	local desync = { target = {},
		track = track, outgoing = not opts.incoming, l7payload = opts.l7payload or "tls_client_hello",
		dis = { tcp = { th_flags = (opts.rst and TH_RST or 0) + (opts.fin and TH_FIN or 0), th_sport = track.port, th_dport = 443, th_ack = opts.ack }, payload = opts.payload or string.rep("x", opts.len or 100) },
		arg = { slot = opts.slot or "tls", home = HOME, pass = tostring(opts.pass or N), first = opts.first, base = opts.base, pri = opts.pri, probe = opts.probe, key = opts.key },
		func_instance = "smart_" .. (opts.slot or "tls"), plan = (opts.plan or plan)()
	}
	if opts.outgoing then desync.outgoing = true end
	smart(nil, desync)
	for _, s in ipairs(called) do if s ~= "always" then return tonumber(s) end end
	return nil
end
local function failconn(host, slot) local c = conn(host); local s = packet(c, { slot = slot }); for i = 1, 3 do packet(c, { retrans = true, slot = slot }) end; return s, c end
local function okconn(host, slot) local c = conn(host); local s = packet(c, { slot = slot }); packet(c, { incoming = true, seq = 18000, slot = slot }); return s, c end
local function rec(host, slot) return SMART.db[(slot or "tls") .. "|" .. host] end
local function later(s) clock = clock + (s or 20) end
-- несколько неудачных соединений подряд, по одному раз в 20 секунд
local function fails(host, k, slot) for i = 1, k or 3 do later(); failconn(host, slot) end end
-- строка /proc/net/tcp: соединение с локальным портом lp, застрявшее (переотправки) или нет
local function tcpline(lp, stuck, uid)
	return string.format("   1: 0200000A:%04X 012AF468:01BB 01 00000000:00000000 %s %08X  %d 0 0 1 0000000000000000 20 4 30 10 -1",
		lp, stuck and "01:00000040" or "00:00000000", stuck and 5 or 0, uid or 10123)
end
local function tcptable(lines) writefile(HOME .. "/tcp", "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" .. table.concat(lines, "\n") .. "\n") end

writefile(HOME .. "/state/smart_names", "tls 1 MartinBacker #1\ntls 2 MartinBacker #2\n")
writefile(HOME .. "/state/smart_net", "wifi-home\n")

section("a new site starts from the first variant and keeps it while it works")
check(okconn("a.example") == 1, "first variant applied")
check(rec("a.example").ok[1] == 1, "the success is counted")
check(okconn("a.example") == 1, "the next connection stays on it")

section("three errors in the window switch a site that opened; one or two do not")
okconn("b.example")
later(); failconn("b.example")
check(rec("b.example").cur == 1, "one error: still on 1")
later(); failconn("b.example")
check(rec("b.example").cur == 1, "two errors: still on 1")
later(); failconn("b.example")
check(rec("b.example").cur ~= 1, "the third one switches")
local nb = rec("b.example").cur
check((rec("b.example").cool[1] or 0) > clock, "and the broken variant cools down")
check(okconn("b.example") == nb, "the new variant is applied")

section("a site that never opened switches after two errors")
later(); failconn("n2.example")
check(rec("n2.example").cur == 1, "one error: still on 1")
later(); failconn("n2.example")
check(rec("n2.example").cur ~= 1, "the second one switches: rare sites do not wait for days")

section("an error between successes does not switch a good variant")
for i = 1, 4 do later(); okconn("g.example") end
later(); failconn("g.example"); later(); okconn("g.example"); later(); failconn("g.example")
later(); okconn("g.example"); later(); failconn("g.example")
check(rec("g.example").cur == 1, "errors here and there, mostly successes — stays")

section("the variant that works best in the network starts new sites")
for _, h in ipairs({ "c.example", "d.example", "e.example" }) do
	fails(h)
	check(rec(h).cur == nb, h .. ": after errors goes to the variant that works for others")
	later(); okconn(h)
end
for _, h in ipairs({ "c.example", "d.example", "e.example", "b.example" }) do later(); okconn(h) end
-- у варианта 1 тоже удачи (a, g), но и ошибки у c, d, e, b
check(okconn("new.example") == nb, "a brand new site starts on the network's best")

section("the no-bypass variant is never the best and is tried last")
for i = 1, 12 do
	local h = "p" .. i .. ".example"
	SMART.db["tls|" .. h] = { cur = N, ok = { [N] = 3 }, err = {}, cool = {}, cooln = {}, streak = 0, sw = 0, seen = clock, dt = clock }
	SMART.ns.tls.ok[N] = (SMART.ns.tls.ok[N] or 0) + 3
end
check(okconn("q.example") == nb, "many sites without bypass do not make it the start")
fails("r.example")
check(rec("r.example").cur ~= N, "a failing site does not jump to no-bypass first")

section("a site that fails everywhere keeps trying, but slowly and without loops")
later(400)
local h = "flaky.example"
okconn(h)   -- однажды он открылся: значит, дело в DPI, и перебор нужен
local seenv, switches, last = {}, 0, nil
for i = 1, 24 do
	okconn("alive" .. (i % 5) .. ".example")
	failconn(h)
	later(10)
	local v = rec(h).cur
	if v ~= last then switches = switches + 1; seenv[v] = true; last = v end
end
local nseen = 0; for _ in pairs(seenv) do nseen = nseen + 1 end
check(nseen >= 3, "it tried several variants (" .. nseen .. ")")
check(switches <= 24 * 10 / 15 + 1, "no more than one switch per 15 seconds (" .. switches .. ")")
check(rec(h).nodpi == nil, "it worked once, so it is still treated as blocked")
fails(h)
check(clock - rec(h).sw < 65, "and it never freezes: errors still move it on")

section("a site that opened once but fails on almost every variant pauses the search")
later(400)
-- набор из 12 вариантов (как базовый TLS): правило — от восьми
local function plan12()
	local p = {}
	for v = 1, 12 do p[#p + 1] = { func = "tf", func_instance = "tf_" .. v, arg = { strategy = tostring(v) }, payload_filter = "all", range = {} } end
	p[#p + 1] = { func = "tf", func_instance = "tf_always", arg = {}, payload_filter = "all", range = {} }
	return p
end
local o12 = { slot = "big", plan = plan12, pass = 12 }
local function big(host, ok)
	local c = conn(host); packet(c, o12)
	if ok then packet(c, { incoming = true, seq = 18000, slot = "big", plan = plan12, pass = 12 })
	else for k = 1, 3 do packet(c, { retrans = true, slot = "big", plan = plan12, pass = 12 }) end end
end
local rare = "rare.example"
big(rare, true)
local paused_at = nil
for i = 1, 600 do
	big("alive" .. (i % 5) .. ".example", true)
	big(rare, false)
	later(10)
	if (rec(rare, "big").nodpi or 0) > clock then paused_at = i; break end
end
check(paused_at ~= nil, "after going round almost all variants it stops (" .. tostring(paused_at) .. " errors)")
if paused_at then
	local rv = rec(rare, "big").cur
	for k = 1, 3 do later(); big(rare, false) end
	check(rec(rare, "big").cur == rv, "no more switching for now")
	check(rec(rare, "big").everok == true, "it is still a site that opened once")
end

section("a site that never worked on any variant is not a DPI problem")
later(400)
local dead = "dead.example"
for i = 1, 24 do okconn("alive" .. (i % 5) .. ".example"); failconn(dead); later(10) end
check((rec(dead).nodpi or 0) > clock, "after failing on every variant it is left alone")
local dv = rec(dead).cur
fails(dead)
check(rec(dead).cur == dv, "no more switching")
local _, dc = okconn(dead); later(5)
os.remove(HOME .. "/state/smart_kill")
tcptable({ tcpline(dc.port, true) }); smart_watch(); smart_watch()
check(readall(HOME .. "/state/smart_kill") == nil, "and its stuck connections are not cut")
tcptable({ tcpline(dc.port, false) })

section("cooling grows when the same variant breaks again")
local cg = "cool.example"
okconn(cg)
local cv = rec(cg).cur
fails(cg)
local first_cool = rec(cg).cool[cv] - clock
rec(cg).cool[cv] = 0; rec(cg).cur = cv; rec(cg).sw = 0; rec(cg).win = {}
fails(cg)
check(rec(cg).cool[cv] - clock > first_cool, "the second cooldown is longer")

section("everything fails at once: the network is down, errors are not counted")
later(200)
for _, x in ipairs({ "x1.example", "x2.example", "x3.example", "x4.example" }) do failconn(x); failconn(x) end
check(rec("x4.example").cur == nb and (rec("x4.example").err[nb] or 0) == 0, "the fourth silent site has no errors")
later(200); okconn("a.example")

section("the module says there is no network: nothing is counted")
later(10)
writefile(HOME .. "/state/smart_net", "offline\n")
later(6)
failconn("off.example"); later(); failconn("off.example"); later(); failconn("off.example")
check(rec("off.example").cur == nb and next(rec("off.example").err) == nil, "no errors while offline")
writefile(HOME .. "/state/smart_net", "wifi-home\n")
later(6); okconn("a.example")

section("a connection keeps its variant even after the site switches")
local kc = conn("keep.example"); local kv = packet(kc)
fails("keep.example")
check(rec("keep.example").cur ~= kv, "the site moved on")
check(packet(kc) == kv, "the old connection still goes on its own variant")

section("mid-stream: a connection that started fine and then got stuck is an error")
later(400)
local ms = "video.example"
local _, m1 = okconn(ms)
local mv = rec(ms).cur
check(rec(ms).ok[mv] == 1, "the start counted as a success")
later(5)
tcptable({ tcpline(m1.port, true), tcpline(port + 100, false) })
smart_watch()
check(next(rec(ms).err) == nil, "one look is not enough: it must still be stuck on the next check")
smart_watch()
check(rec(ms).ok[mv] == 1 and (rec(ms).err[mv] or 0) == 1, "then it is an error of that variant, and the start still counts as a success")
local kill = readall(HOME .. "/state/smart_kill") or ""
check(kill:find("4 104.244.42.1 " .. m1.port, 1, true) ~= nil, "and is handed to the module to be cut (" .. kill:gsub("\n", " ") .. ")")
smart_watch()
check((rec(ms).err[mv] or 0) == 1, "the same stuck connection is counted once")
later(20); local _, m2 = okconn(ms); later(5)
tcptable({ tcpline(m2.port, true) }); smart_watch(); smart_watch()
check(rec(ms).cur == mv, "a second mid-stream stall is not enough yet")
later(20); local _, m3 = okconn(ms); later(5)
tcptable({ tcpline(m3.port, true) }); smart_watch(); smart_watch()
check(rec(ms).cur ~= mv, "a third mid-stream stall switches the variant")
tcptable({ tcpline(m3.port, false) })

section("mid-stream: only apps are watched, not root processes (proxies, the module itself)")
later(400); os.remove(HOME .. "/state/smart_kill")
local _, rc = okconn("rootproxy.example")
later(5)
tcptable({ tcpline(rc.port, true, 0) }); smart_watch(); smart_watch()
check(next(rec("rootproxy.example").err) == nil, "a stuck root socket is not an error")
check(readall(HOME .. "/state/smart_kill") == nil, "and is not cut")
tcptable({})

section("mid-stream: stuck at three sites at once is the network, not DPI")
later(400); os.remove(HOME .. "/state/smart_kill")
local s1, s2, s3 = select(2, okconn("n1.example")), select(2, okconn("n2.example")), select(2, okconn("n3.example"))
later(15)
tcptable({ tcpline(s1.port, true), tcpline(s2.port, true), tcpline(s3.port, true) })
SMART.lastok = clock - 20
smart_watch(); smart_watch()
check((rec("n1.example").err[rec("n1.example").cur] or 0) == 0, "no errors counted")
check(readall(HOME .. "/state/smart_kill") == nil, "nothing is cut")

section("a connection that stalls at ~16 KB is an error")
later(400)
local st = "stall.example"
okconn("alive1.example")
local t1 = conn(st); local st0 = packet(t1); packet(t1, { incoming = true, seq = 14500, len = 1400 })
later(10)
local t2 = conn(st); packet(t2); packet(t2, { incoming = true, seq = 14500, len = 1400 })
later(10)
local t3 = conn(st); packet(t3); packet(t3, { incoming = true, seq = 14500, len = 1400 })
later(20)
packet(conn(st))
check(rec(st).cur ~= st0, "switched after three stalled connections")
local sm = "small.example"
local u1 = conn(sm); packet(u1); packet(u1, { incoming = true, seq = 9000, len = 1400 })
later(100)
packet(conn(sm))
check(next(rec(sm).err) == nil, "a small reply long ago is not a stall")

section("parallel connections: the stalled one is noticed, not just the last")
-- 19.11: приложения (teleweb) открывают соединения параллельно — замершее на
-- 16 КБ перекрывалось свежим, и обрыв не засчитывался
do
	later(400)
	local pk = "par.example"
	local p1 = conn(pk); local v0 = packet(p1); packet(p1, { incoming = true, seq = 14500, len = 1400 })
	local p2 = conn(pk); packet(p2); packet(p2, { incoming = true, seq = 30000 })   -- параллельное, живое
	check((rec(pk).err[v0] or 0) == 0, "a second connection opened alongside a live one does not make the first a «stall»")
	later(5)
	packet(conn(pk))                                -- новое: p1 молчит 5 с на 15 КБ
	check((rec(pk).err[v0] or 0) > 0, "the stalled one among parallel connections is an error of its variant")
end

section("one key for a whole profile (Telegram over Cloudflare)")
-- 19.11: teleweb перебирает два десятка доменов — у каждого был свой учёт, и
-- обрыв у одного домена не засчитывался: следующее соединение шло к другому
do
	later(400)
	local K = { slot = "tls_tg", key = "telegram-ws" }
	local function k(extra) local t = {}; for a, b in pairs(K) do t[a] = b end; for a, b in pairs(extra or {}) do t[a] = b end; return t end
	local a1 = conn("kws2.aaa.co.uk"); local v0 = packet(a1, k()); packet(a1, k({ incoming = true, seq = 14500, len = 1400 }))
	later(5)
	local b1 = conn("kws4.bbb.co.uk"); packet(b1, k())
	check(rec("telegram-ws", "tls_tg") ~= nil and rec("aaa.co.uk", "tls_tg") == nil, "all its domains are one site in what is learned")
	check((rec("telegram-ws", "tls_tg").err[v0] or 0) > 0, "a stall on one domain counts when the app moves on to another")
end

section("old events weigh less")
local ag = rec("g.example")
local okw = ag.ok[1]
later(3 * 3600); okconn("g.example")
check(ag.ok[1] < okw * 0.25 + 1.01, "three hours later old successes count about an eighth")

section("learned data is saved per network and a new network starts from a copy")
later(30); okconn("a.example")
local f = readall(HOME .. "/smart/wifi-home.tsv")
check(f and f:find("^#v4") ~= nil, "the file has the v4 header")
check(f and f:find("tls\tb%.example\t" .. nb .. "\t") ~= nil, "wifi-home.tsv has b.example on its variant")
writefile(HOME .. "/state/smart_net", "mobile-25001\n")
later(6)
check(okconn("b.example") == nb, "the new network starts from the copy")
fails("b.example")
local mob = rec("b.example").cur
check(mob ~= nb, "and changes on its own")
later(30); okconn("a.example")
writefile(HOME .. "/state/smart_net", "wifi-home\n")
later(6)
check(okconn("b.example") == nb, "back on Wi‑Fi the Wi‑Fi choice is still there")
writefile(HOME .. "/state/smart_net", "mobile-25001\n")
later(6); okconn("a.example")
check(rec("b.example").cur == mob, "back on mobile — the mobile one")

section("a file from an old test build is not loaded")
writefile(HOME .. "/smart/old.tsv", "# slot\thost\tcur\twins\tfails\tflips\tfreeze\tseen\ntls\tz.example\t3\t3:5\t\t0\t0\t1\n")
writefile(HOME .. "/state/smart_net", "old\n")
later(6); okconn("a.example")
check(rec("z.example") == nil, "the old format is ignored")
writefile(HOME .. "/smart/v2old.tsv", "#v2 slot\thost\tcur\tok\terr\tcool\tseen\ntls\tco.uk\t6\t\t6:9.0\t\t1\ntls\tkeep.example\t2\t2:3.0\t\t0:9999999999\t1\n")
writefile(HOME .. "/state/smart_net", "v2old\n")
later(6); okconn("a.example")
check(rec("co.uk") == nil, "a co.uk record from the previous build is dropped")
check(rec("keep.example") and rec("keep.example").nodpi == nil, "a «not DPI» mark of the previous build is dropped (it came from false stalls)")
check(rec("keep.example").everok == true, "a site with successes counts as one that opened")
later(30); okconn("a.example")
local v3 = readall(HOME .. "/smart/v2old.tsv") or ""
check(v3:find("^#v4") ~= nil, "the file is saved in the new format")
check(v3:find("keep%.example\t2\t[^\n]*\te\n") ~= nil, "with the «opened» flag")

section("mid-stream: stuck sockets to several servers at once (any app) are the network")
later(400); os.remove(HOME .. "/state/smart_kill")
local _, w1 = okconn("weak.example"); later(5)
local function tcpline_ip(lp, iphex) return tcpline(lp, true):gsub("012AF468", iphex) end
tcptable({ tcpline(w1.port, true), tcpline_ip(50001, "0101A8C0"), tcpline_ip(50002, "0201A8C0") })
smart_watch(); smart_watch()
check(next(rec("weak.example").err) == nil, "a weak signal stalls everything: no error for the site")
check(readall(HOME .. "/state/smart_kill") == nil, "and nothing is cut")
tcptable({})

section("mid-stream: a reused port of another server is not the site's connection")
later(400)
local _, pr = okconn("reuse.example"); later(5)
tcptable({ tcpline_ip(pr.port, "0101A8C0") }); smart_watch(); smart_watch()
check(next(rec("reuse.example").err) == nil, "the local port now talks to another address — ignored")
tcptable({})

section("mid-stream: IPv4 through an IPv6 socket (::ffff:a.b.c.d) is matched")
later(400)
local _, v6c = okconn("mapped.example"); later(5)
writefile(HOME .. "/tcp", "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ..
	string.format("   1: 0000000000000000FFFF00000200000A:%04X 0000000000000000FFFF0000012AF468:01BB 01 00000000:00000000 01:00000040 00000005  10123 0 0 1 0000000000000000 20 4 30 10 -1\n", v6c.port))
smart_watch(); smart_watch()
check((rec("mapped.example").err[rec("mapped.example").cur] or 0) >= 1 or next(rec("mapped.example").err) ~= nil, "the stall is seen")
tcptable({})

section("a site that works but stalls mid-stream on many variants is never «not DPI»")
later(400)
local yt = "youtube-like.example"
for i = 1, 12 do
	local _, yc = okconn(yt); later(5)
	tcptable({ tcpline(yc.port, true) }); smart_watch(); smart_watch(); tcptable({})
	later(20)
end
check(rec(yt).nodpi == nil, "it opened every time — mid-stream stalls never make it «not DPI»")
check(rec(yt).everok == true, "it is remembered as a site that opened")

section("«not DPI» puts the site back on its starting variant")
later(400)
local nd = "never.example"
local start_v = select(1, failconn(nd))
for i = 1, 16 do okconn("alive" .. (i % 5) .. ".example"); failconn(nd); later(10) end
check((rec(nd).nodpi or 0) > clock, "never opened, failed from the start everywhere — «not DPI»")
check(rec(nd).cur == start_v, "and it is back on the variant it started with, not the last one tried")

section("a short answer and a normal close is a success, the server's reset after it is not DPI")
later(400)
local sh = "short.example"
local c = conn(sh); packet(c); packet(c, { incoming = true, seq = 1, len = 900 })
packet(c, { fin = true })
check((rec(sh).ok[rec(sh).cur] or 0) == 1, "a 900-byte answer closed with FIN counts as a success")
packet(c, { incoming = true, rst = true, seq = 950, len = 0 })
check(next(rec(sh).err) == nil, "the reset the server answers the close with is not an error")
local c2 = conn(sh); packet(c2); packet(c2, { fin = true })
check((rec(sh).ok[rec(sh).cur] or 0) == 1, "closed without any answer — not a success")
local c3 = conn(sh); packet(c3); packet(c3, { incoming = true, rst = true, seq = 1, len = 0 })
check((rec(sh).err[rec(sh).cur] or 0) == 1, "a reset before any answer and without a close is still an error")

section("YouTube-like: many short answers and resets after close never make it «not DPI»")
later(400)
local yt2 = "yt-short.example"
for i = 1, 20 do
	local cc = conn(yt2); packet(cc); packet(cc, { incoming = true, seq = 1, len = 1200 })
	packet(cc, { fin = true }); packet(cc, { incoming = true, rst = true, seq = 1250, len = 0 })
	later(10)
end
check(next(rec(yt2).err) == nil, "no errors at all")
check(rec(yt2).nodpi == nil and rec(yt2).everok, "it is a site that opens")

section("SoundCloud-like: a working variant with rare errors stays, and the site comes back to it")
later(400)
local sc = "soundcloud-like.example"
for i = 1, 5 do
	for j = 1, 5 do later(); okconn(sc) end
	later(); failconn(sc)
end
check(rec(sc).cur == 1, "five successes to one error, over and over — it stays on 1")
later(); failconn(sc); later(); failconn(sc); later(); failconn(sc)
check(rec(sc).cur == 1, "even three errors in a row do not move a variant with a long good history")
later(); failconn(sc)
local sc2 = rec(sc).cur
check(sc2 ~= 1, "the fourth one does")
later(400)
fails(sc)
check(rec(sc).cur == 1, "when the new one breaks too, the site goes back to the one that worked, not further away")

section("an app that resets the connection after the answer — a success")
later(400)
local ar = "appreset.example"
local c1 = conn(ar); packet(c1); packet(c1, { incoming = true, seq = 1, len = 1500 })
packet(c1, { rst = true, outgoing = true })
check((rec(ar).ok[1] or 0) == 1 and next(rec(ar).err) == nil, "a 1.5 KB answer, then the app's own reset: a success")
local c2 = conn(ar); packet(c2); packet(c2, { rst = true, outgoing = true })
check((rec(ar).ok[1] or 0) == 1 and next(rec(ar).err) == nil, "the app gave up before any answer: neither")

section("a server reset after its answer is not DPI")
later(30)
local sr = "srvreset.example"
local c3 = conn(sr); packet(c3); packet(c3, { incoming = true, seq = 1, len = 1233 })
packet(c3, { incoming = true, rst = true, seq = 1240, len = 0 })
check(next(rec(sr).err) == nil, "a reset after 1.2 KB of the server's answer is not an error")

section("keep-alive: an answered connection that stays alive is a success")
later(400)
local ka = "keepalive.example"
local kc1 = conn(ka); packet(kc1); packet(kc1, { incoming = true, seq = 1, len = 900 })
check(next(rec(ka).ok) == nil, "900 bytes and still open: not yet")
tcptable({ tcpline(kc1.port, false) })
later(10); smart_watch()
check(next(rec(ka).ok) == nil, "10 seconds later: not yet")
later(25); smart_watch()
check((rec(ka).ok[1] or 0) == 1, "alive half a minute without getting stuck: a success")
tcptable({})

section("a connection that works for minutes weighs more than a short error")
later(400)
local lw = "longwork.example"
local _, lc = okconn(lw)
tcptable({ tcpline(lc.port, false) })
for i = 1, 8 do later(60); smart_watch() end
tcptable({})
local lv = rec(lw).cur
check(math.abs((rec(lw).ok[lv] or 0) - 4) < 0.3, "one connection that worked 8 minutes counts as four successes (" .. string.format("%.2f", rec(lw).ok[lv] or 0) .. ")")
fails(lw)
check(rec(lw).cur == lv, "three short errors after it do not move the site")

section("the watcher does not count a failed connection twice")
later(400); os.remove(HOME .. "/state/smart_kill")
local dw = "double.example"
okconn(dw); okconn(dw)
local dv = rec(dw).cur
local _, dfc = failconn(dw)
check((rec(dw).err[dv] or 0) == 1, "the retransmissions are one error")
later(5)
tcptable({ tcpline(dfc.port, true) }); smart_watch(); smart_watch()
check((rec(dw).err[dv] or 0) == 1, "the watcher sees it stuck and does not add a second")
check((readall(HOME .. "/state/smart_kill") or ""):find(" " .. dfc.port, 1, true) ~= nil, "but still cuts it so the app reconnects")
tcptable({})

section("frozen after the first answer: the next request on the connection is resent with no reply")
later(400); os.remove(HOME .. "/state/smart_kill")
local fz = "frozen.example"
-- короткий ответ API (1,4 КБ): сервер ответил, его пакеты ещё видны
local function apiconn(h)
	local c = conn(h); packet(c); packet(c, { incoming = true, seq = 1, len = 1400 }); return c
end
local fc = apiconn(fz)
local fv = rec(fz).cur
packet(fc, { seq = 101, len = 325 })
packet(fc, { seq = 101, len = 325 }); packet(fc, { seq = 101, len = 325 })
check(next(rec(fz).err) == nil, "two resends are not enough (a lost packet and a probe happen)")
packet(fc, { seq = 101, len = 325 })
check((rec(fz).err[fv] or 0) == 1, "the third resend of the same request with no reply: an error of that variant")
check((readall(HOME .. "/state/smart_kill") or ""):find(" " .. fc.port, 1, true) ~= nil, "and the connection is cut at once, so the app opens a new one")
packet(fc, { seq = 101, len = 325 })
check((rec(fz).err[fv] or 0) == 1, "counted once")
later(20); os.remove(HOME .. "/state/smart_kill")
local fc2 = apiconn(fz)
packet(fc2, { seq = 101, len = 325 }); packet(fc2, { seq = 101, len = 325 }); packet(fc2, { seq = 101, len = 325 })
packet(fc2, { incoming = true, seq = 1401, len = 200 })
packet(fc2, { seq = 101, len = 325 })
check((rec(fz).err[fv] or 0) == 1, "a reply from the server between resends: not frozen")
-- как у видео на мобильной сети: потери, повторы разных сегментов, сервер подтверждает
later(20)
local fc3 = apiconn(fz)
packet(fc3, { seq = 101, len = 64 }); packet(fc3, { seq = 165, len = 1024 }); packet(fc3, { seq = 1189, len = 546 })
packet(fc3, { seq = 1189, len = 546 }); packet(fc3, { seq = 101, len = 64 }); packet(fc3, { seq = 1189, len = 546 })
check((rec(fz).err[fv] or 0) == 1, "resends of different segments are ordinary losses, not a freeze")
-- большой ответ: дальше 19 КБ пакеты сервера не видны, обнулить счёт нечем
later(20)
local fc4 = conn(fz); packet(fc4); packet(fc4, { incoming = true, seq = 18000, len = 1400 })
local e4 = rec(fz).err[fv] or 0
packet(fc4, { seq = 101, len = 325 }); for i = 1, 4 do packet(fc4, { seq = 101, len = 325 }) end
check((rec(fz).err[fv] or 0) == e4, "after 18 KB of the answer the server is not seen: no verdict")
check(readall(HOME .. "/state/smart_kill") == nil, "and nothing is cut")
later(20)
local e5 = rec(fz).err[fv] or 0
local fc5 = conn(fz); packet(fc5); packet(fc5); packet(fc5); packet(fc5)
check((rec(fz).err[fv] or 0) == e5, "resends before any answer are left to the usual detector")

section("stuck before any answer is an error of the start, not mid-stream")
later(400)
local sb = "stuckbefore.example"
local sbc = conn(sb); local sbv = packet(sbc)
later(5)
tcptable({ tcpline(sbc.port, true) }); smart_watch(); smart_watch()
check((rec(sb).err[sbv] or 0) == 1 and rec(sb).early[sbv], "one error, marked as an error of the start")
tcptable({})

section("tuning: a variant that worked and broke is first tried with another parameter")
later(400)
-- набор с настоящими именами функций: подстраиваются только их параметры
local got = {}
local function rec_args(name) return function(ctx, desync) got[#got + 1] = name .. ":" .. (desync.arg.blob or "") .. ":" .. (desync.arg.repeats or "") .. ":" .. (desync.arg.tls_mod or "") .. ":" .. (desync.arg.pos or ""); return VERDICT_PASS end end
local real_fake, real_ms = fake, multisplit
fake, multisplit = rec_args("fake"), rec_args("multisplit")
local function mplan()
	return {
		{ func = "fake", func_instance = "fake_1", arg = { blob = "tls_google", repeats = "2", tls_mod = "rnd,dupsid,sni=www.google.com", strategy = "1" }, payload_filter = "all", range = {} },
		{ func = "multisplit", func_instance = "multisplit_2", arg = { pos = "1,midsld", strategy = "1" }, payload_filter = "all", range = {} },
		{ func = "fake", func_instance = "fake_3", arg = { blob = "stun", repeats = "6", strategy = "2" }, payload_filter = "all", range = {} },
		{ func = "tf", func_instance = "tf_3", arg = { strategy = "3" }, payload_filter = "all", range = {} },
	}
end
local MO = { slot = "mt", plan = mplan, pass = 3 }
local function mok(h) local c = conn(h); packet(c, MO); packet(c, { incoming = true, seq = 18000, slot = "mt", plan = mplan, pass = 3 }); return c end
local function mfail(h) local c = conn(h); packet(c, MO); for i = 1, 3 do packet(c, { retrans = true, slot = "mt", plan = mplan, pass = 3 }) end; return c end
local mh = "tune.example"
got = {}; mok(mh)
check(got[1] == "fake:tls_google:2:rnd,dupsid,sni=www.google.com:" and got[2] == "multisplit::::1,midsld", "the author's variant runs as written (" .. tostring(got[1]) .. ")")
for i = 1, 3 do later(); mok(mh) end
for i = 1, 5 do later(); mfail(mh) end
local mid = rec(mh, "mt").cur
check(mid > 100 and SMART.mut.mt[mid] and SMART.mut.mt[mid].base == 1, "it moved to a tuned variant of the same one (" .. mid .. ")")
check(#SMART.mut.mt[mid].ch == 1, "with exactly one parameter changed")
later(); got = {}; mok(mh)
local diff = 0
if got[1] ~= "fake:tls_google:2:rnd,dupsid,sni=www.google.com:" then diff = diff + 1 end
if got[2] ~= "multisplit::::1,midsld" then diff = diff + 1 end
check(#got >= 2 and diff == 1, "the tuned variant runs the same blocks with one value changed (" .. table.concat(got, " | ") .. ")")
check((rec(mh, "mt").ok[mid] or 0) == 1, "its success is its own")
-- проба отладочного замера на сайте с подстроенным вариантом: он и работает,
-- а не «без обхода» (номер подстройки больше числа вариантов профиля)
writefile(HOME .. "/state/smart_bench", "1 1\n"); writefile(HOME .. "/state/smart_bench.0", mh .. " - " .. clock .. "\n")
later(6); got = {}; mok(mh)
check(#got >= 2, "a benchmark name probe on a tuned variant runs that variant, not without bypass (" .. #got .. " blocks)")
os.remove(HOME .. "/state/smart_bench"); os.remove(HOME .. "/state/smart_bench.0"); later(6)
later(30); okconn("a.example")
local mf = readall(HOME .. "/smart/" .. (readall(HOME .. "/state/smart_net") or ""):gsub("%s+$", "") .. ".tsv") or ""
check(mf:find("\n#m\tmt\t" .. mid .. "\t1\t") ~= nil, "it is saved with the network")
local here = (readall(HOME .. "/state/smart_net") or ""):gsub("%s+$", "")
writefile(HOME .. "/state/smart_net", "wifi-elsewhere\n"); later(6); okconn("a.example")
SMART.mut.mt = nil
writefile(HOME .. "/state/smart_net", here .. "\n"); later(6); okconn("a.example")
check(SMART.mut.mt and SMART.mut.mt[mid] and SMART.mut.mt[mid].base == 1 and #SMART.mut.mt[mid].ch == 1, "and loaded back with it")
check(rec(mh, "mt").cur == mid, "the site is still on it")
-- другой сайт, у которого вариант 1 тоже сломался, может взять уже удачную подстройку
local mh2 = "tune2.example"
for i = 1, 3 do later(); mok(mh2) end
SMART.mutt.mt = clock + 3600 -- новых подстроек не делать: есть удачная
for i = 1, 5 do later(); mfail(mh2) end
check(rec(mh2, "mt").cur == mid, "another site whose variant broke picks up the tuning that already helped")
-- неудачная и никем не используемая подстройка через час удаляется
SMART.mut.mt[999] = { base = 2, ch = { { i = 1, k = "repeats", val = "8" } }, t = clock }
later(3700); okconn("a.example"); SMART.dirty = true; later(30); okconn("a.example")
check(SMART.mut.mt[999] == nil and SMART.mut.mt[mid] ~= nil, "a tuning that helped nobody is removed after an hour, a good one stays")
fake, multisplit = real_fake, real_ms

section("shared zones: every co.uk site is its own site")
later(30)
okconn("kws2.ebally.co.uk"); okconn("www.bbc.co.uk")
check(rec("ebally.co.uk") ~= nil and rec("bbc.co.uk") ~= nil, "ebally.co.uk and bbc.co.uk, not one co.uk")
check(rec("co.uk") == nil, "there is no co.uk record")
okconn("foo.workers.dev")
check(rec("foo.workers.dev") ~= nil, "workers.dev sites are separate too")
check(rec("example") == nil and rec("a.example") ~= nil, "ordinary domains are still second level")

section("no hostname yet: a TLS connection is not recorded, mtproto goes by address")
local nh = conn(nil); nh.l7proto = "tls"
local before_n = 0; for _ in pairs(SMART.db) do before_n = before_n + 1 end
packet(nh)
local after_n = 0; for _ in pairs(SMART.db) do after_n = after_n + 1 end
check(after_n == before_n, "no record for a TLS connection without a name")
local mt = conn(nil); mt.l7proto = "mtproto"
host_ip = function() return "149.154.167.51" end
packet(mt)
check(rec("149.154.167.51") ~= nil, "mtproto has no name and is keyed by address")

section("the journal tells what smart mode decided")
local jr = readall(HOME .. "/logs/smart.log") or ""
check(jr:find("b.example: MartinBacker #1 → MartinBacker #2", 1, true) ~= nil, "a switch is in the journal, with variant names")
check(jr:find("подстройк", 1, true) ~= nil, "so is tuning")
check(jr:find("не похоже на блокировку", 1, true) ~= nil, "and «not DPI»")
check(jr:find("застряло", 1, true) ~= nil, "and cut connections")

section("strategies mode: the statistics observer only counts")
do
	local function sp(track, opts)
		opts = opts or {}
		local tcp = track.pos.direct.tcp
		if opts.retrans then tcp.uppos_prev, tcp.pos = 200, 100 else tcp.uppos_prev, tcp.pos = 0, 100 end
		tcp.rseq = opts.seq or 1
		if opts.incoming then tcp.pos = (opts.seq or 1) + (opts.len or 1400) end
		local desync = { track = track, outgoing = not opts.incoming, l7payload = "tls_client_hello",
			dis = { tcp = { th_flags = (opts.rst and TH_RST or 0) + (opts.fin and TH_FIN or 0), th_sport = track.port, th_dport = 443 }, payload = string.rep("x", opts.len or 100) },
			arg = { home = HOME, name = "alt2" }, func_instance = "smartstat_1" }
		return smartstat(nil, desync)
	end
	SMART_STAT.name = nil
	local c1 = conn("a.example"); sp(c1); local v = sp(c1, { incoming = true, seq = 18000 })
	check(v == nil, "it returns no verdict: packets pass as the strategy decides")
	local c2 = conn("b.example"); sp(c2); for i = 1, 3 do sp(c2, { retrans = true }) end
	local c3 = conn("c.example"); sp(c3); sp(c3, { incoming = true, seq = 1, len = 900 }); sp(c3, { fin = true })
	local c4 = conn("d.example"); sp(c4); sp(c4, { incoming = true, rst = true, seq = 1, len = 0 })
	check(SMART_STAT.ok == 2 and SMART_STAT.err == 2, "successes and errors are counted (" .. SMART_STAT.ok .. "/" .. SMART_STAT.err .. ")")
	sp(c1, { incoming = true, seq = 30000 })
	check(SMART_STAT.ok == 2, "a decided connection is not counted again")
	later(30); local c5 = conn("e.example"); sp(c5); sp(c5, { incoming = true, seq = 18000 })
	later(30); sp(conn("f.example"))   -- сохраняется не чаще раза в 20 с, на следующем пакете
	local sf = readall(HOME .. "/state/strat_stat") or ""
	check(sf:find("^alt2\t3\t2\t") ~= nil, "and saved per strategy (" .. sf:gsub("\n", " ") .. ")")
end

section("the extended pool joins the search only when enabled")
do
	local function run(h)
		local seen = {}
		-- сайт хоть раз открылся — ошибки дальше не принимаются за «не DPI»
		local c0 = conn(h); packet(c0, { slot = "pool", base = 2, pass = 9 }); packet(c0, { incoming = true, seq = 18000, slot = "pool", base = 2, pass = 9 })
		for i = 1, 10 do
			later(); local c = conn(h); local v = packet(c, { slot = "pool", base = 2, pass = 9 })
			seen[v or 0] = true
			for k = 1, 3 do packet(c, { retrans = true, slot = "pool", base = 2, pass = 9 }) end
			okconn("anchor.example")   -- связь есть: ошибки — не от сети
		end
		return seen
	end
	local s1 = run("pool1.example")
	check(s1[1] and s1[2] and not s1[3] and not s1[4], "off: only the base set (1–2) is tried")
	writefile(HOME .. "/state/smart_pool", "ext\n"); later(6)
	local s2 = run("pool2.example")
	check(s2[3] or s2[4], "on: variants past the base set are tried too")
	os.remove(HOME .. "/state/smart_pool"); later(6)
	-- набор — список номеров: варианта 2 в нём нет, хотя он «внутри» диапазона
	local seen = {}
	local c0 = conn("pool3.example"); packet(c0, { slot = "pool3", base = "1,3-4", pass = 9 }); packet(c0, { incoming = true, seq = 18000, slot = "pool3", base = "1,3-4", pass = 9 })
	for i = 1, 10 do
		later(); local c = conn("pool3.example"); local v = packet(c, { slot = "pool3", base = "1,3-4", pass = 9 }); seen[v or 0] = true
		for k = 1, 3 do packet(c, { retrans = true, slot = "pool3", base = "1,3-4", pass = 9 }) end
		okconn("anchor.example")
	end
	check(seen[1] and seen[3] and not seen[2], "a list: only its numbers are tried (1, 3, 4 — not 2)")
	later(); local v = packet(conn("pool2.example"), { slot = "pool", base = 2, pass = 9 })
	check(v == 1 or v == 2, "off again: a site sitting on a pool variant goes back to the base set (" .. tostring(v) .. ")")
end

section("untried variants: the priority ones first, then the base set, the pool last")
do
	-- 12.11: на МТС Youtube_circular перестал проходить; с первого (21) перебор
	-- шёл по номерам 22, 23, 24… и до hardcorp74 (1), который проходил, не
	-- доходил десятки минут
	writefile(HOME .. "/state/smart_pool", "ext\n"); later(6)
	local O = { slot = "order", plan = plan12, pass = 12, first = "5", base = "1,5-6,9", pri = "9" }
	local function o(extra) local t = {}; for k, v in pairs(O) do t[k] = v end; for k, v in pairs(extra or {}) do t[k] = v end; return t end
	local order, last = {}, nil
	for i = 1, 30 do
		later(); local c = conn("order.example"); local v = packet(c, o())
		if v ~= last then order[#order + 1] = v; last = v end
		for k = 1, 3 do packet(c, o({ retrans = true })) end
		okconn("anchor.example")
		if #order >= 5 then break end
	end
	local str = table.concat(order, ",")
	check(order[1] == 5 and order[2] == 9, "first the start variant, then the priority one (pri=9), not the next number: " .. str)
	check(order[3] == 1 and order[4] == 6, "then the rest of the base set: " .. str)
	check(order[5] and order[5] ~= 12 and not ({ [1] = 1, [5] = 1, [6] = 1, [9] = 1 })[order[5]], "the extended pool only after the whole base set: " .. str)
	os.remove(HOME .. "/state/smart_pool"); later(6)
end

section("debug benchmark: the variant is forced and nothing is learned")
do
	-- замер оборвался: файлы остались — сайт на обычном обучении
	writefile(HOME .. "/state/smart_bench", "2 12345\n")
	writefile(HOME .. "/state/smart_bench.1", "bench.example 0\n")
	later(6)
	check(packet(conn("bench.example")) ~= nil, "a record without time (an older version) is ignored")
	writefile(HOME .. "/state/smart_bench.1", "bench.example 0 " .. (clock - 120) .. "\n")
	check(packet(conn("bench.example")) ~= nil, "a record older than a minute (the benchmark died) is ignored")
	local function bw(v) writefile(HOME .. "/state/smart_bench.1", "bench.example " .. v .. " " .. clock .. "\n") end
	bw(3)
	local c = conn("www.bench.example")
	check(packet(c) == 3, "the connection runs on the variant the benchmark asked for")
	for i = 1, 3 do packet(c, { retrans = true }) end
	local r = rec("bench.example")
	check(not r or ((r.err[3] or 0) == 0 and (r.ok[3] or 0) == 0), "its failure is not learned")
	local seen = readall(HOME .. "/state/smart_bench.seen") or ""
	check(seen:find("bench.example\ttls\t4\t3", 1, true) ~= nil, "the profile it landed in is reported (" .. seen:gsub("\n", " ") .. ")")
	bw(0)
	called = {}
	check(packet(conn("bench.example")) == nil and called[1] == "always", "variant 0: no bypass, only the common instances")
	bw(99)
	check(packet(conn("bench.example")) == nil, "a variant this profile does not have: no bypass")
	local cur = rec("bench.example") and rec("bench.example").cur
	bw("-")
	local pv = packet(conn("bench.example"))
	check(pv ~= nil and pv == cur, "a name probe («-»): the site's learned variant, not without bypass (" .. tostring(pv) .. ")")
	check((readall(HOME .. "/state/smart_bench.seen") or ""):find("bench.example\ttls\t4\t" .. tostring(cur), 1, true) ~= nil, "and its profile is reported")
	check(okconn("other.example") ~= nil, "other sites are not touched")
	os.remove(HOME .. "/state/smart_bench"); later(6)
	local v = packet(conn("bench.example"))
	check(v ~= nil, "benchmark over: the site is handled by the smart mode again")
end

section("a slow answer is a failure of the variant")
-- часы с долями секунды: замедление видно по интервалам между пакетами
local fclock = 5000
clock_getfloattime = function() return fclock end
-- соединение, ответ которого идёт пакетами по 1400 байт с интервалом gap;
-- think — пауза сервера перед ответом
local function rated(host, gap, think, ip)
	local c = conn(host)
	if ip then c.ip = ip end
	packet(c)
	local seq = 1
	for i = 1, 11 do
		fclock = fclock + (i == 4 and (think or gap) or gap)
		packet(c, { incoming = true, seq = seq, len = 1400 })
		seq = seq + 1400
	end
	fclock = fclock + 5
	return c
end
local function errs(host) local r = rec(host); local e = 0; for _, w in pairs(r and r.err or {}) do e = e + w end; return e end
SMART.rate, SMART.raten = nil, 0
for i = 1, 6 do later(); rated("fast" .. i .. ".example", 0.002) end
check(SMART.rate and SMART.rate > 200000, "the usual speed of the network is learned from ordinary connections (" .. math.floor(SMART.rate or 0) .. " B/s)")
later(); rated("slowgh.example", 0.5)
check(errs("slowgh.example") >= 1, "an answer crawling at ~3 KB/s here, where others get hundreds, is an error of its variant")
check((readall(HOME .. "/logs/smart.log") or ""):find("slowgh.example: медленно", 1, true) ~= nil, "and the smart log says so with the speed")
later(); rated("think.example", 0.002, 3)
check(errs("think.example") == 0, "a server that thinks 3 s and then answers fast is not slow")
-- медленная сама по себе сеть: всё по 3 КБ/с — это не замедление
SMART.rate, SMART.raten = nil, 0
for i = 1, 6 do later(); rated("edge" .. i .. ".example", 0.5) end
later(); rated("edgeslow.example", 0.5)
check(errs("edgeslow.example") == 0, "on a network that is slow for everyone a slow site is not blamed on the variant")
SMART.rate, SMART.raten = nil, 0
later(); rated("early.example", 0.5)
check(errs("early.example") == 0, "no verdict before the usual speed of the network is known")

section("a server that takes the ClientHello and stays silent")
-- ТСПУ глушит ответ: ClientHello подтверждён (переотправок нет), ответа нет;
-- браузер ждал бы свои 30 секунд. Соединение живо в таблице, но не застряло
later(400); os.remove(HOME .. "/state/smart_kill")
host_ip = function(d) return d.track.ip or "104.244.42.1" end
local function aliveline(lp, iphex) local l = tcpline(lp, false); return iphex and l:gsub("012AF468", iphex) or l end
local sc = conn("silent.example"); sc.ip = "192.168.1.9"; local sv = packet(sc)
later(2); tcptable({ aliveline(sc.port, "0901A8C0") }); smart_watch()
check(next(rec("silent.example").err) == nil, "two seconds of silence are not judged yet")
later(3); smart_watch()
check((rec("silent.example").err[sv] or 0) > 0, "after four seconds of silence the variant gets an error")
check((readall(HOME .. "/state/smart_kill") or ""):find(" " .. sc.port .. "\n", 1, true) ~= nil, "and the connection is cut: the app reconnects at once")
check((readall(HOME .. "/logs/smart.log") or ""):find("silent.example: сервер 192.168.1.9 принял ClientHello и молчит", 1, true) ~= nil, "the smart log says so, with the server address")
smart_watch()
check((rec("silent.example").err[sv] or 0) <= 1.01, "counted once")
later(400); os.remove(HOME .. "/state/smart_kill")
local tc = conn("talk.example"); tc.ip = "192.168.1.9"; packet(tc); packet(tc, { incoming = true, seq = 1, len = 1400 })
later(5); tcptable({ aliveline(tc.port, "0901A8C0") }); smart_watch()
check(next(rec("talk.example").err) == nil, "a server that answered is not silent")
-- журнал test16: восстановление сеанса TLS — ответ всего 203 байта
local rs = conn("resume.example"); rs.ip = "192.168.1.9"; packet(rs); packet(rs, { incoming = true, seq = 1, len = 203 })
later(5); tcptable({ aliveline(rs.port, "0901A8C0") }); smart_watch()
check(next(rec("resume.example").err) == nil, "a 203-byte answer (TLS session resumption) is an answer")
-- журнал test16: пакеты сервера nfqws2 уже не видит (лимит очереди), но
-- телефон подтверждает его данные — ответ был
local bl = conn("blind.example"); bl.ip = "192.168.1.9"
packet(bl, { ack = 1000 }); for i = 1, 6 do packet(bl, { incoming = true, len = 0 }) end
packet(bl, { ack = 5400, len = 0, outgoing = true })
later(5); tcptable({ aliveline(bl.port, "0901A8C0") }); smart_watch()
check(next(rec("blind.example").err) == nil, "server data acknowledged by the phone counts as an answer even when nfqws2 did not see it")
-- пакетов в обе стороны столько, что дальше их не видно: не судим
local fl = conn("flood.example"); fl.ip = "192.168.1.9"; packet(fl)
for i = 1, 12 do packet(fl, { incoming = true, len = 0 }) end
later(5); tcptable({ aliveline(fl.port, "0901A8C0") }); smart_watch()
check(next(rec("flood.example").err) == nil, "past the visible packets of a connection there is nothing to judge")
later(400); os.remove(HOME .. "/state/smart_kill")
local q1, q2, q3 = conn("q1.example"), conn("q2.example"), conn("q3.example")
q1.ip, q2.ip, q3.ip = "192.168.1.1", "192.168.1.2", "192.168.1.3"
packet(q1); packet(q2); packet(q3); later(5)
tcptable({ aliveline(q1.port, "0101A8C0"), aliveline(q2.port, "0201A8C0"), aliveline(q3.port, "0301A8C0") }); smart_watch()
check(next(rec("q1.example").err) == nil and next(rec("q2.example").err) == nil, "silent servers everywhere at once are the network, not DPI: no errors")
tcptable({})

section("a variant that just worked on the same servers is tried first by a site that never opened")
-- SoundCloud на CloudFront: API (graph.soundcloud.com) открывался на варианте,
-- а картинки и музыка (i1/al.sndcdn.com) на тех же адресах (одна /24) — свой
-- сайт без единой удачи, и перебор до этого варианта так и не дошёл
local function ipconn(h, ip) local c = conn(h); c.ip = ip; return c end
local function ipok(h, ip) local c = ipconn(h, ip); local v = packet(c, { slot = "cdn" }); packet(c, { incoming = true, seq = 18000, slot = "cdn" }); return v end
local function ipfail(h, ip) local c = ipconn(h, ip); local v = packet(c, { slot = "cdn" }); for i = 1, 3 do packet(c, { retrans = true, slot = "cdn" }) end; return v end
later(400)
local api, media = "api-like.example", "media-like.example"
for _, v in ipairs({ 1, 1, 2, 2 }) do later(); ipfail(api, "18.165.122.6") end
check(rec(api, "cdn").cur == 3, "the API site found its variant by search: 3")
later(); check(ipok(api, "18.165.122.48") == 3, "and opens on it")
later(); check(ipfail(media, "18.165.122.19") == 1, "a new site on the same servers (/24) starts as any new site: the start does not change")
later(); ipfail(media, "18.165.122.19")
check(rec(media, "cdn").cur == 3, "but it never opened, and after two errors it goes to the variant that works on its servers (3): " .. rec(media, "cdn").cur)
-- сайт, что ещё ни разу не открылся, на смене варианта — тоже к нему, а не
-- к следующему по номеру
-- в сети лучшие — 1 и 2 (на других серверах они открывают всё), а на
-- серверах SoundCloud работает только 3
for k = 1, 40 do
	local h = "net-" .. k .. ".example"
	later(1); packet(ipconn(h, "99.0." .. k .. ".1"), { slot = "cdn" }); rec(h, "cdn").cur = (k % 2) + 1
	ipok(h, "99.0." .. k .. ".1")
end
later(); local lead = ipok("fresh.example", "77.7.7.7")
check(lead == 1 or lead == 2, "1 and 2 are now the best in the network: new sites elsewhere start on them: " .. tostring(lead))
local img = "img-like.example"
later(); ipfail(img, "10.1.1.5")
local imgv = rec(img, "cdn").cur
check(imgv == 1 or imgv == 2, "a site on other servers starts on the network's best and fails: " .. imgv)
later(); ipok(api, "10.1.1.9")
later(); ipfail(img, "10.1.1.5")
check(rec(img, "cdn").cur == 3, "after its second error it goes to the variant that just worked on its servers (3), not by the network's statistics: " .. rec(img, "cdn").cur)
-- сайт, что сам уже работал, выбирает по своей истории, как прежде
local own = "own-like.example"
later(); ipok(own, "10.2.2.1"); later(); ipok(own, "10.2.2.1")
local ownv = rec(own, "cdn").cur
check(ownv == 1 or ownv == 2, "a site that works on its own variant keeps it")
later(); ipok(api, "10.2.2.7")
check(rec(own, "cdn").cur == ownv, "a neighbour's success does not move it")

section("slots are separate")
check(okconn("b.example", "quic") == 1, "the same site in another slot starts fresh")

section("hostfakesplit_alt: the parts go in the altorder=1 order of zapret 1")
-- начало, фейковое имя (с порчей), конец, настоящее имя; порча — только у фейка
do
	local sent, keep = {}, { rawsend_payload_segmented, resolve_range, rawsend_opts, rawsend_opts_base, reconstruct_opts,
		direction_check, payload_check, replay_first, replay_drop_set, direction_cutoff_opposite, genhost }
	rawsend_payload_segmented = function(d, part, off, opts) sent[#sent + 1] = { part = part, off = off, fool = opts.fooling }; return true end
	resolve_range = function() return { 5, 9 } end            -- имя — байты 5..9 (с 1)
	rawsend_opts = function() return {} end; rawsend_opts_base = function() return {} end; reconstruct_opts = function() return {} end
	direction_check = function() return true end; payload_check = function() return true end
	replay_first = function() return true end; replay_drop_set = function() end; direction_cutoff_opposite = function() end
	genhost = function(n, h) return string.rep("f", n) end
	local data = "AAAAhosthBBBB"                           -- 4 байта, имя «hosth», 4 байта
	local v = hostfakesplit_alt(nil, { dis = { tcp = {}, payload = data }, arg = { host = "www.google.com", tcp_ts = "-600000" }, l7payload = "tls_client_hello" })
	local order = {}
	for _, x in ipairs(sent) do order[#order + 1] = x.part .. "@" .. x.off end
	check(table.concat(order, " ") == "AAAA@0 fffff@4 BBBB@9 hosth@4", "before, fake host, after, real host: " .. table.concat(order, " "))
	check(sent[2].fool.tcp_ts == "-600000", "the fake host gets the fooling")
	check(sent[1].fool.tcp_ts == nil and sent[4].fool.tcp_ts == nil, "the real parts do not")
	check(v == VERDICT_DROP, "and the original packet is dropped")
	rawsend_payload_segmented, resolve_range, rawsend_opts, rawsend_opts_base, reconstruct_opts,
		direction_check, payload_check, replay_first, replay_drop_set, direction_cutoff_opposite, genhost = unpack(keep)
end

section("CircumVolve Phase 3: mechanism family Stochastic Jump and failure-cause routing")
do
	local orig_fake, orig_ws, orig_reo, orig_hfs = fake, wssize, tls_ext_reorder, hostfakesplit
	fake = function(c, d) called[#called + 1] = d.arg.strategy; return VERDICT_PASS end
	wssize = function(c, d) called[#called + 1] = d.arg.strategy; return VERDICT_PASS end
	tls_ext_reorder = function(c, d) called[#called + 1] = d.arg.strategy; return VERDICT_PASS end
	hostfakesplit = function(c, d) called[#called + 1] = d.arg.strategy; return VERDICT_PASS end

	local function fam_plan()
		return {
			{ func = "fake", func_instance = "f1", arg = { strategy = "1", tcp_ts = "-1000", repeats = "11" }, payload_filter = "all", range = {} },
			{ func = "fake", func_instance = "f2", arg = { strategy = "2", tcp_ts = "-5000", repeats = "6" }, payload_filter = "all", range = {} },
			{ func = "fake", func_instance = "f3", arg = { strategy = "3", tcp_ts = "-600000", repeats = "2" }, payload_filter = "all", range = {} },
			{ func = "tls_ext_reorder", func_instance = "r4", arg = { strategy = "4", mode = "sni_last" }, payload_filter = "all", range = {} },
			{ func = "wssize", func_instance = "w5", arg = { strategy = "5", wsize = "1" }, payload_filter = "all", range = {} },
			{ func = "hostfakesplit", func_instance = "h6", arg = { strategy = "6", host = "mail.ru" }, payload_filter = "all", range = {} },
			{ func = "tf", func_instance = "p7", arg = { strategy = "7" }, payload_filter = "all", range = {} },
		}
	end
	local function fp(host, opts)
		opts = opts or {}
		opts.slot = "famtest"
		opts.pass = 7
		opts.plan = fam_plan
		return packet(host, opts)
	end

	-- Fail two variants of fake_ts (1 and 2): Stochastic Jump must skip remaining fake_ts (3) and jump to an orthogonal family
	later(400)
	local jc1 = conn("jump.example"); fp(jc1); for _ = 1, 3 do fp(jc1, { retrans = true }) end
	later(); local jc2 = conn("jump.example"); fp(jc2); for _ = 1, 3 do fp(jc2, { retrans = true }) end
	local rj = rec("jump.example", "famtest")
	check(rj and rj.cur ~= 1 and rj.cur ~= 2 and rj.cur ~= 3 and rj.cur ~= 7,
		"after 2 fake_ts variants fail, Stochastic Jump leaves fake_ts (variant 3 skipped -> cur=" .. tostring(rj and rj.cur) .. ")")

	-- TLS fatal alert (decode_error = 50) on ext_reorder (4) triggers immediate switch on first failure + server_incompat ban
	later(400)
	local sc = conn("strict.example")
	-- Force cur to ext_reorder (4) to observe server rejection reaction directly
	fp(sc)
	rec("strict.example", "famtest").cur = 4
	local sc2 = conn("strict.example")
	check(fp(sc2) == 4, "strict site tries ext_reorder (4)")
	-- TLS v1.2 Alert record (0x15 03 03, len=2, level=fatal(2), decode_error(50=0x32))
	fp(sc2, { incoming = true, seq = 1, len = 7, payload = "\x15\x03\x03\x00\x02\x02\x32" })
	local rs = rec("strict.example", "famtest")
	check(rs and rs.cur ~= 4, "TLS fatal alert switches immediately without retrying ext_reorder (-> " .. tostring(rs and rs.cur) .. ")")
	check(rs and (rs.cool[4] or 0) > clock and rs.fam_ban and (rs.fam_ban["ext_reorder"] or 0) > clock,
		"server_incompat cools variant 4 and bans ext_reorder family for host")

	-- HTTP 400 Bad Request before ok triggers server_incompat immediately too
	later(400)
	local hc = conn("http400.example")
	fp(hc, { l7payload = "http_req" })
	rec("http400.example", "famtest").cur = 4
	local hc2 = conn("http400.example")
	fp(hc2, { l7payload = "http_req" })
	fp(hc2, { incoming = true, l7payload = "http_reply", seq = 1, len = 64, payload = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n" })
	check(rec("http400.example", "famtest").cur ~= 4, "HTTP 400 response triggers server_incompat immediate switch")

	-- Slow 16 KB stall triggers slow16k cause and prioritizes wssize / hostfakesplit
	later(400)
	local c1 = conn("throttled.example"); fp(c1)
	rec("throttled.example", "famtest").cur = 1
	local c1b = conn("throttled.example"); fp(c1b)
	fp(c1b, { incoming = true, seq = 15000, len = 1400 })
	later(3)
	local c1c = conn("throttled.example"); fp(c1c)
	-- c1b reached 15KB (everok=true -> need=3 errors); fail two more connections so variant 1 switches
	later(); local c1d = conn("throttled.example"); fp(c1d); for _ = 1, 3 do fp(c1d, { retrans = true }) end
	later(); local c1e = conn("throttled.example"); fp(c1e); for _ = 1, 3 do fp(c1e, { retrans = true }) end
	local rt = rec("throttled.example", "famtest")
	check(rt and (rt.cur == 5 or rt.cur == 6 or rt.cur == 4),
		"slow16k failure-cause routing prefers wssize/hostfakesplit/ext_reorder (cur=" .. tostring(rt and rt.cur) .. ")")

	fake, wssize, tls_ext_reorder, hostfakesplit = orig_fake, orig_ws, orig_reo, orig_hfs
end

section("geneva_c + d2k: no-TS hotspot fallback, QUIC 1-RTT, RST_INJECT, THROTTLE CV, HTTP 451")
do
	later(400)
	local last_args = nil
	function capture_tf(ctx, desync)
		called[#called + 1] = desync.arg.strategy or "always"
		last_args = desync.arg
		return VERDICT_PASS
	end
	local function ts_plan()
		return {
			{ func = "capture_tf", func_instance = "f_ts", arg = { strategy = "1", tcp_ts = "-1000", repeats = "4" }, payload_filter = "all", range = {} },
			{ func = "capture_tf", func_instance = "f_bs", arg = { strategy = "2", tcp_ts = "-1000", badsum = "1" }, payload_filter = "all", range = {} },
			{ func = "tf", func_instance = "p3", arg = { strategy = "3" }, payload_filter = "all", range = {} },
		}
	end
	local c_nots = conn("winhotspot.example")
	packet(c_nots, { slot = "hots", pass = 3, plan = ts_plan })
	local d_nots = { target = {}, track = conn("winhotspot.example"), outgoing = true, l7payload = "tls_client_hello",
		dis = { tcp = { th_flags = 0, th_sport = 45001, th_dport = 443, options = {} }, payload = string.rep("x", 100) },
		arg = { slot = "hots", home = HOME, pass = "3" }, func_instance = "smart_hots", plan = ts_plan() }
	last_args = nil
	smart(nil, d_nots)
	check(last_args and last_args.tcp_ts == nil and last_args.ip_autottl == "-2,3-20" and last_args.ip_ttl == "4",
		"client without TCP Timestamp substitutes ip_autottl/ip_ttl fallback instead of sending unfooled fake")

	local d_ts = { target = {}, track = conn("phone.example"), outgoing = true, l7payload = "tls_client_hello",
		dis = { tcp = { th_flags = 0, th_sport = 45002, th_dport = 443, options = { { kind = TCP_KIND_TS, data = "12345678" } } }, payload = string.rep("x", 100) },
		arg = { slot = "hots", home = HOME, pass = "3" }, func_instance = "smart_hots", plan = ts_plan() }
	last_args = nil
	smart(nil, d_ts)
	check(last_args and last_args.tcp_ts == "-1000" and last_args.ip_autottl == nil,
		"client with TCP Timestamp preserves tcp_ts fooling")

	-- RST_INJECT by TTL delta >= 2 even after ANSWER bytes received
	later(400)
	local ri = "rstinj.example"
	local cr1 = conn(ri)
	local function ip_pkt(track, opts)
		local tcp = track.pos.direct.tcp
		tcp.rseq = opts.seq or 1
		if opts.incoming then tcp.pos = (opts.seq or 1) + (opts.len or 1400) end
		local d = { target = {}, track = track, outgoing = not opts.incoming, l7payload = "tls_client_hello",
			dis = { ip = { ip_ttl = opts.ttl }, tcp = { th_flags = (opts.rst and TH_RST or 0) + (opts.fin and TH_FIN or 0), th_sport = track.port, th_dport = 443 }, payload = string.rep("x", opts.len or 100) },
			arg = { slot = "tls", home = HOME, pass = "4" }, func_instance = "smart_tls", plan = plan() }
		smart(nil, d)
	end
	ip_pkt(cr1, { seq = 1, ttl = 64 })
	ip_pkt(cr1, { incoming = true, seq = 1, len = 1000, ttl = 55 })
	ip_pkt(cr1, { incoming = true, rst = true, seq = 1001, len = 0, ttl = 55 })
	check((rec(ri).err[1] or 0) == 0, "matching TTL RST after 1KB is accepted as server reset")
	local cr2 = conn(ri)
	ip_pkt(cr2, { seq = 1, ttl = 64 })
	ip_pkt(cr2, { incoming = true, seq = 1, len = 1000, ttl = 55 })
	ip_pkt(cr2, { incoming = true, rst = true, seq = 1001, len = 0, ttl = 128 })
	check((rec(ri).err[1] or 0) >= 1 and rec(ri).last_cause == "rst_inject",
		"RST with TTL delta >= 2 after 1KB is flagged as rst_inject")

	-- QUIC 1-RTT gate against server PTO storms
	later(400)
	local qh = "quicpto.example"
	local qc = { hostname = qh, l7proto = "quic", lua_state = {}, port = 51000,
		pos = { direct = { pcounter = 1 }, reverse = { pcounter = 0 } } }
	local long_init = "\xc3\x00\x00\x00\x01\x04ABCD\x04EFGH\x00\x10" .. string.rep("\xaa", 16)
	local long_hs_plus_short = "\xe3\x00\x00\x00\x01\x02AA\x02BB\x05" .. string.rep("\xbb", 5) .. "\x42" .. string.rep("\xcc", 24)
	local function qpkt(incoming, payload, pout, pin)
		qc.pos.direct.pcounter = incoming and pin or pout
		qc.pos.reverse.pcounter = incoming and pout or pin
		local d = { target = {}, track = qc, outgoing = not incoming, l7payload = incoming and "unknown" or "quic_initial",
			dis = { udp = { uh_sport = 51000, uh_dport = 443 }, payload = payload },
			arg = { slot = "qtest", home = HOME, pass = "4" }, func_instance = "smart_qtest", plan = plan() }
		smart(nil, d)
	end
	qpkt(false, long_init, 1, 0)
	qpkt(true, long_init, 1, 2)
	qpkt(true, long_init, 1, 4)
	check(next(rec(qh, "qtest").ok) == nil, "QUIC Long Header PTO retransmissions alone do not earn false ok")
	qpkt(true, long_hs_plus_short, 1, 5)
	check((rec(qh, "qtest").ok[1] or 0) == 1, "coalesced Handshake + 1-RTT Short Header confirms real QUIC success")

	local qh_fail = "quicfail.example"
	local qcf = { hostname = qh_fail, l7proto = "quic", lua_state = {}, port = 51001,
		pos = { direct = { pcounter = 4 }, reverse = { pcounter = 1 } } }
	smart(nil, { target = {}, track = qcf, outgoing = true, l7payload = "quic_initial",
		dis = { udp = { uh_sport = 51001, uh_dport = 443 }, payload = long_init },
		arg = { slot = "qtest", home = HOME, pass = "4" }, func_instance = "smart_qtest", plan = plan() })
	check((rec(qh_fail, "qtest").err[1] or 0) >= 1 and rec(qh_fail, "qtest").last_cause == "udp_noanswer",
		"UDP/QUIC timeout records udp_noanswer rather than early_rst")

	-- HTTP 451 denial keeps bypass without penalizing
	later(400)
	local h451 = conn("legal451.example")
	packet(h451, { l7payload = "http_req" })
	packet(h451, { incoming = true, l7payload = "http_reply", seq = 1, len = 64, payload = "HTTP/1.1 451 Unavailable For Legal Reasons\r\nContent-Length: 0\r\n\r\n" })
	packet(h451, { fin = true })
	check((rec("legal451.example").ok[1] or 0) >= 1 and next(rec("legal451.example").err) == nil,
		"HTTP 451 legal denial keeps bypass as working instead of failing")

	-- High-CV bursty cellular link vs cross-network plateau
	later(400)
	SMART.rate, SMART.raten, SMART.slow_recent = nil, 0, {}
	for i = 1, 6 do later(); rated("fastcv" .. i .. ".example", 0.002) end
	local jc = conn("jitter.example")
	packet(jc)
	local jseq = 1
	for i = 1, 8 do
		fclock = fclock + (i % 2 == 0 and 2.5 or 0.001)
		packet(jc, { incoming = true, seq = jseq, len = 2500 })
		jseq = jseq + 2500
	end
	check(errs("jitter.example") == 0, "high-CV bursty radio stall is not misclassified as steady TSPU throttling")

	later(400)
	rated("cross1.example", 0.5, nil, "198.51.100.10")
	later(2)
	rated("cross2.example", 0.5, nil, "203.0.113.20")
	check(errs("cross2.example") == 0, "cross-network slowdown suppresses throttling false error")

	-- check_net() clears slow_recent when switching networks
	later(400)
	SMART.slow_recent = { ["198.51.100"] = fclock }
	writefile(HOME .. "/state/smart_net", "wifi-switched\n")
	later(6)
	packet(conn("netswitch.example"))
	check(next(SMART.slow_recent) == nil, "check_net() clears SM.slow_recent on network switch")

	-- step_needs_ts() recognizes ip6_hopbyhop2 and ip6_destopt2 as existing fooling
	later(400)
	local function ext6_plan()
		return {
			{ func = "capture_tf", func_instance = "f_hbh2", arg = { strategy = "1", tcp_ts = "-1000", ip6_hopbyhop2 = "1" }, payload_filter = "all", range = {} },
			{ func = "capture_tf", func_instance = "f_dst2", arg = { strategy = "2", tcp_ts = "-1000", ip6_destopt2 = "1" }, payload_filter = "all", range = {} },
		}
	end
	local c_hbh2 = conn("hbh2.example")
	SMART.db["ext6|hbh2.example"] = { cur = 1, ok = {}, err = {}, cool = {}, cooln = {}, win = {}, seen = clock }
	last_args = nil
	smart(nil, { target = {}, track = c_hbh2, outgoing = true, l7payload = "tls_client_hello",
		dis = { tcp = { th_flags = 0, th_sport = c_hbh2.port, th_dport = 443, options = {} }, payload = string.rep("x", 100) },
		arg = { slot = "ext6", home = HOME, pass = "2" }, func_instance = "smart_ext6", plan = ext6_plan() })
	check(last_args and last_args.tcp_ts == "-1000" and last_args.ip_autottl == nil,
		"step_needs_ts skips autottl fallback when ip6_hopbyhop2 fooling is present")
	local c_dst2 = conn("dst2.example")
	SMART.db["ext6|dst2.example"] = { cur = 2, ok = {}, err = {}, cool = {}, cooln = {}, win = {}, seen = clock }
	last_args = nil
	smart(nil, { target = {}, track = c_dst2, outgoing = true, l7payload = "tls_client_hello",
		dis = { tcp = { th_flags = 0, th_sport = c_dst2.port, th_dport = 443, options = {} }, payload = string.rep("x", 100) },
		arg = { slot = "ext6", home = HOME, pass = "2" }, func_instance = "smart_ext6", plan = ext6_plan() })
	check(last_args and last_args.tcp_ts == "-1000" and last_args.ip_autottl == nil,
		"step_needs_ts skips autottl fallback when ip6_destopt2 fooling is present")

	-- slow16k records 1 error (not 2) on a single stalled connection even if subsequent connections open
	later(400)
	SMART.rate, SMART.raten, SMART.slow_recent = nil, 0, {}
	local cs16 = conn("slow16once.example")
	packet(cs16)
	packet(cs16, { incoming = true, seq = 14800, len = 1400 })
	later(3)
	packet(conn("slow16once.example"))
	later(3)
	packet(conn("slow16once.example"))
	local r16 = rec("slow16once.example")
	check(errs("slow16once.example") == 1 and r16 and r16.last_cause == "slow16k",
		"slow16k stall counts exactly 1 error and sets last_cause=slow16k (got " .. tostring(errs("slow16once.example")) .. ")")

	-- smart() benchmark matches raw_host even when desync.arg.key maps host to a group key
	later(400)
	writefile(HOME .. "/state/smart_bench", "1 99999\n")
	later(6)
	writefile(HOME .. "/state/smart_bench.0", "discordapp.com 3 " .. clock .. "\n")
	local pv_raw = packet(conn("cdn.discordapp.com"), { key = "discord" })
	local seen_raw = readall(HOME .. "/state/smart_bench.seen") or ""
	check(pv_raw == 3 and seen_raw:find("discordapp.com\ttls\t4\t3", 1, true) ~= nil,
		"smart() raw_host benchmark runs requested variant even with arg.key remap (got " .. tostring(pv_raw) .. ")")
	os.remove(HOME .. "/state/smart_bench"); os.remove(HOME .. "/state/smart_bench.0")

	-- Switch back to wifi-home BEFORE seeding SMART.db so check_net() doesn't replace it mid-test
	writefile(HOME .. "/state/smart_net", "wifi-home\n"); later(6)
	packet(conn("rehome.example"))

	-- A failed publication must leave the profile eligible for retry.
	local rename = os.rename
	os.rename = function() return nil, "simulated I/O failure" end
	SMART.dirty = true
	later(65)
	packet(conn("rehome.example"))
	check(SMART.dirty, "failed rename does not mark profile clean")
	os.rename = rename

	-- MAX_HOSTS (3000) offline db_cap enforcement
	for i = 1, 3050 do
		SMART.db["tls|cap" .. i .. ".example"] = { cur = 1, ok = {}, err = {}, cool = {}, cooln = {}, win = {}, seen = clock - i }
	end
	later(65)
	SMART.dirty = false
	packet(conn("capnew.example"))
	check(rec("capnew.example") ~= nil, "newest record survives pruning at capacity")
	local dbn = 0
	for _ in pairs(SMART.db) do dbn = dbn + 1 end
	check(dbn == 3000, "SMART.db is capped at MAX_HOSTS (3000) even when offline/non-dirty (actual: " .. dbn .. ")")

	-- slot_inst + slot_base_k caches survive fresh per-packet plan tables and index traversal consumes plan cleanly
	local cb = conn("cache_base.example")
	local bp = { slot = "cslot", base = "1,4", pass = 4 }
	packet(cb, bp)
	local ref_isbase = SMART.isbase["cslot"]
	packet(conn("cache_base2.example"), bp)
	check(SMART.slot_inst["cslot"] == "smart_cslot" and SMART.isbase["cslot"] == ref_isbase,
		"SMART.slot_inst preserves base_set table across distinct per-packet plan tables")
	local d_idx = { target = {}, track = cb, outgoing = true, l7payload = "tls_client_hello",
		dis = { tcp = { th_flags = 0, th_sport = cb.port, th_dport = 443 }, payload = string.rep("x", 100) },
		arg = { slot = "cslot", home = HOME, pass = "4" }, func_instance = "smart_cslot", plan = plan() }
	smart(nil, d_idx)
	check(d_idx.plan ~= nil and #d_idx.plan == 0, "index-based traversal leaves empty non-nil desync.plan table")
end

section("YouTube WS window handling")
do
	local d = {
		func_instance = "youtube_ws", outgoing = true,
		arg = { wsize = "1", scale = "1" },
		track = { lua_state = {}, pos = { direct = { tcp = { scale = 4 } } } },
		dis = { tcp = { th_win = 128, options = {} }, payload = "first data" }
	}
	check(wssize_fixer(nil, d) == VERDICT_MODIFY and d.dis.tcp.th_win == 1,
		"wssize_fixer applies the profile window through the first payload")
	d.dis.payload = ""
	d.dis.tcp.th_win = 128
	check(wssize_fixer(nil, d) == VERDICT_MODIFY and d.dis.tcp.th_win == 1024,
		"subsequent ACKs compensate the window scale exactly once")
	d.dis.tcp.th_win = 0
	check(wssize_fixer(nil, d) == VERDICT_PASS and d.dis.tcp.th_win == 0,
		"window compensation preserves a zero window")
	d.dis.tcp.th_win = 16384
	check(wssize_fixer(nil, d) == VERDICT_MODIFY and d.dis.tcp.th_win == 65535,
		"window compensation saturates without wrapping")
	d.outgoing, d.dis.tcp.th_win = false, 128
	check(wssize_fixer(nil, d) == VERDICT_PASS and d.dis.tcp.th_win == 128,
		"the outgoing fixer leaves the incoming window unchanged")
end

section("zapret-auto condition cache")
do
	local d = { func_instance = "test_auto", arg = { cond_code = "return desync.outgoing" }, outgoing = true }
	local first = cond_lua(d)
	local cached = _G.test_auto_cond_code
	d.outgoing = false
	check(first == true and cond_lua(d) == false, "cond_lua reads the current packet on every call")
	check(type(cached) == "function" and _G.test_auto_cond_code == cached and _G.test_auto_cond_cond_code == nil,
		"cond_lua reuses the per-instance _cond_code cache key")
	_G.test_auto_cond_code = nil
end

io.write("\n", failed == 0 and "PASS" or "FAIL", "  ", total - failed, " of ", total, " checks passed\n")
os.exit(failed == 0 and 0 or 1)
