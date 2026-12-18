-- custom helper for nfqws2
-- load after zapret-lib.lua and zapret-antidpi.lua:
--   --lua-init=@/mnt/g/Privacy/zapret2_custom/fakemultidisorder.lua
--
-- usage example:
--   --lua-desync=fakemultidisorder:fake_blob=fake_default_tls:pos=1,midsld+1:seqovl=host:seqovl_pattern=0x1603030000
--
-- behavior:
--   real payload is split like multidisorder and sent from last segment to first
--   by default only the first original-order segment is faked, and that fake is sent first
--   this reduces packet count versus fake-all-parts while targeting the bytes DPI usually cares about most
--   fake data is taken from fake_blob at the same byte offsets; if it is shorter, the tail is padded with pattern or zero bytes

local function fakemultidisorder_has_fake_protection(arg)
	return arg.badsum or arg.fool or
		arg.ip_ttl or arg.ip6_ttl or arg.ip_autottl or arg.ip6_autottl or
		arg.ip6_hopbyhop or arg.ip6_hopbyhop2 or arg.ip6_destopt or arg.ip6_destopt2 or arg.ip6_routing or arg.ip6_ah or
		arg.tcp_seq or arg.tcp_ack or arg.tcp_ts or arg.tcp_md5 or
		arg.tcp_flags_set or arg.tcp_flags_unset or arg.tcp_nop_del
end

-- nfqws2 custom : "multidisorder" with interleaved "fake"
-- standard args : direction, payload, fooling, ip_id, rawsend, reconstruct
-- FOOLING AND REPEATS APPLIED ONLY TO FAKES. real parts keep only ip_id and tcp_ts_up, like fakeddisorder
-- arg : pos=<posmarker list> . position marker list. for example : "1,host,midsld+1,-10"
-- arg : fake_blob=<blob> - fake payload source. slices are taken from matching offsets
-- arg : pattern=<blob> - padding pattern for fake slices when fake_blob is shorter. default - zero byte
-- arg : fake_count=N - how many initial original-order segments to fake before real disorder. default - 1
-- arg : fake_all - fake all segments before real disorder
-- arg : unsafe_fake - do not auto-enable badsum on fake packets when no explicit fake fooling was requested
-- arg : nofakeN - skip N-th fake segment in original segment numbering, for example nofake1 or nofake3
-- arg : seqovl=<posmarker> . same semantics as multidisorder: decrease seq number of the second segment in the original order
-- arg : seqovl_pattern=<blob> . override pattern
-- arg : blob=<blob> - use this data instead of desync.dis.payload/reasm_data as real payload
-- arg : optional - skip if blob/fake_blob is absent. use zero pattern if seqovl_pattern or pattern blob is absent
-- arg : tls_mod=<list> - optional TLS modifications for fake_blob, same format as in fake()
-- arg : nodrop - do not drop current dissect
local function standalone_opts(desync)
	local fake_reconstruct = reconstruct_opts(desync)
	if not desync.arg.unsafe_fake and not fakemultidisorder_has_fake_protection(desync.arg) then
		fake_reconstruct.badsum = true
		if b_debug then DLOG("fakemultidisorder: enabled badsum for fake packets by default") end
	end
	return {
		rawsend = rawsend_opts(desync),
		reconstruct = fake_reconstruct,
		ipfrag = {},
		ipid = desync.arg,
		fooling = desync.arg
	}
end

function fakemultidisorder(ctx, desync)
	return nfqws_fakemultidisorder(ctx, desync, standalone_opts)
end
