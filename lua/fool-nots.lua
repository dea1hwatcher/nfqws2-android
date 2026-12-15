-- Hotspot non-TS fallback fooling for zapret2 apply_fooling().
-- Windows / tethering clients often omit TCP Timestamps (TCP_KIND_TS),
-- leaving tcp_ts=/tcp_ts_up fakes accepted by the server; apply out-of-window
-- th_seq/th_ack fallback only when the packet carries no TCP timestamp option.

function fool_nots(dis, fooling_options)
	if dis and dis.tcp and not find_tcp_option(dis.tcp.options, TCP_KIND_TS) then
		if not fooling_options or not fooling_options.tcp_seq then
			dis.tcp.th_seq = u32add(dis.tcp.th_seq, -10000)
		end
	end
end

function fool_nots_ack(dis, fooling_options)
	if dis and dis.tcp and not find_tcp_option(dis.tcp.options, TCP_KIND_TS) then
		if not fooling_options or not fooling_options.tcp_ack then
			dis.tcp.th_ack = u32add(dis.tcp.th_ack, -66000)
		elseif not fooling_options.tcp_seq then
			dis.tcp.th_seq = u32add(dis.tcp.th_seq, -10000)
		end
	end
end
