-- custom helper for nfqws2
-- load after zapret-lib.lua and zapret-antidpi.lua:
--   --lua-init=@/mnt/g/Privacy/zapret2_custom/fakemultisplit.lua
--
-- usage example:
--   --lua-desync=fakemultisplit:fake_blob=fake_default_tls:pos=1,midsld:seqovl=5:seqovl_pattern=0x1603030000
--
-- behavior:
--   real payload is split like multisplit
--   before each real segment a fake segment of the same sequence range is sent
--   fake data is taken from fake_blob at the same byte offsets; if it is shorter, the tail is padded with pattern or zero bytes

-- nfqws2 custom : "multisplit" with interleaved "fake"
-- standard args : direction, payload, fooling, ip_id, rawsend, reconstruct
-- FOOLING AND REPEATS APPLIED ONLY TO FAKES. real parts keep only ip_id and tcp_ts_up, like fakedsplit
-- arg : pos=<posmarker list> . position marker list. for example : "1,host,midsld+1,-10"
-- arg : fake_blob=<blob> - fake payload source. slices are taken from matching offsets
-- arg : pattern=<blob> - padding pattern for fake slices when fake_blob is shorter. default - zero byte
-- arg : nofakeN - skip N-th fake segment, for example nofake1 or nofake3
-- arg : seqovl=N . decrease seq number of the first real segment by N and fill N bytes with pattern (default - all zero)
-- arg : seqovl_pattern=<blob> . override seqovl pattern
-- arg : blob=<blob> - use this data instead of desync.dis.payload/reasm_data as real payload
-- arg : optional - skip if blob/fake_blob is absent. use zero pattern if seqovl_pattern or pattern blob is absent
-- arg : tls_mod=<list> - optional TLS modifications for fake_blob, same format as in fake()
-- arg : nodrop - do not drop current dissect
local function standalone_opts(desync)
	return {
		rawsend = rawsend_opts(desync),
		reconstruct = reconstruct_opts(desync),
		ipfrag = {},
		ipid = desync.arg,
		fooling = desync.arg
	}
end

function fakemultisplit(ctx, desync)
	return nfqws_fakemultisplit(ctx, desync, standalone_opts)
end
