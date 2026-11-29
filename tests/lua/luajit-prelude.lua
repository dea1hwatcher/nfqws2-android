-- Runs tests/lua/test_smart.lua in standalone LuaJIT without the nfqws2 binary
-- (used by tests/module/test_smart.sh when NFQWS2_TEST_BIN is unset).
-- Provides runtime stubs normally supplied by the nfqws2 engine: bitwise operations,
-- logger, pid/clock entropy, modulo 2^32 arithmetic.
NFQWS2_COMPAT_VER = 6
local bit = require("bit")
bitand, bitor, bitxor, bitnot = bit.band, bit.bor, bit.bxor, bit.bnot
bitlshift, bitrshift = bit.lshift, bit.rshift
DLOG = function() end
DLOG_ERR = function() end
DLOG_CONDUP = function() end
TH_FIN, TH_SYN, TH_RST, TH_PUSH, TH_ACK, TH_URG = 1, 2, 4, 8, 16, 32
VERDICT_PASS, VERDICT_MODIFY, VERDICT_DROP = 0, 1, 2
VERDICT_MASK, VERDICT_PRESERVE_NEXT = 3, 4
HEXDUMP_DLOG_MAX = 32
IP_BASE_LEN = IP_BASE_LEN or 20
IP6_BASE_LEN = IP6_BASE_LEN or 40
TCP_BASE_LEN = TCP_BASE_LEN or 20
UDP_BASE_LEN = UDP_BASE_LEN or 8
ICMP_BASE_LEN = ICMP_BASE_LEN or 8
TCP_KIND_END = TCP_KIND_END or 0
TCP_KIND_NOOP = TCP_KIND_NOOP or 1
IPPROTO_AH = IPPROTO_AH or 51
getpid = function() return 1 end
gettid = function() return 1 end
clock_gettime = function() return os.time(), 0 end
u16add = u16add or function(...) local s = 0; for _, x in ipairs({ ... }) do s = s + x end; return s % 65536 end
u32add = u32add or function(...) local s = 0; for _, x in ipairs({ ... }) do s = s + x end; return s % 4294967296 end
divint = divint or function(a, b) return math.floor(a / b) end
u8 = u8 or function(s, off) off = off or 1; if off < 1 or off > #s then return nil end; return string.byte(s, off) end
u16 = u16 or function(s, off) off = off or 1; if off < 1 or off + 1 > #s then return nil end; local a, b = string.byte(s, off, off + 1); return a * 256 + b end
u24 = u24 or function(s, off) off = off or 1; if off < 1 or off + 2 > #s then return nil end; local a, b, c = string.byte(s, off, off + 2); return (a * 65536) + (b * 256) + c end
u32 = u32 or function(s, off) off = off or 1; if off < 1 or off + 3 > #s then return nil end; local a, b, c, d = string.byte(s, off, off + 3); return ((a * 256 + b) * 256 + c) * 256 + d end
bu8 = bu8 or function(v) return string.char(math.floor(v) % 256) end
bu16 = bu16 or function(v) v = math.floor(v) % 65536; return string.char(math.floor(v / 256), v % 256) end
bu24 = bu24 or function(v) v = math.floor(v) % 16777216; return string.char(math.floor(v / 65536), math.floor(v / 256) % 256, v % 256) end
bu32 = bu32 or function(v) v = math.floor(v) % 4294967296; return string.char(math.floor(v / 16777216), math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256) end
parse_hex = parse_hex or function(h)
	if type(h) ~= "string" then return nil end
	local clean = h:gsub("%s+", "")
	if (#clean % 2) ~= 0 or clean:find("[^0-9a-fA-F]") then return nil end
	return (clean:gsub("..", function(cc) return string.char(tonumber(cc, 16)) end))
end
