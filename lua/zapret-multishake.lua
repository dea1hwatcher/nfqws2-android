--[[

NFQWS2 MULTISHAKE - Multi-host Stealth Fakesplit Variant

Usage:
--lua-init=@zapret-lib.lua --lua-init=@zapret-antidpi.lua --lua-init=@zapret-multishake.lua

FUNCTIONS:

hostfakesplit_multi - multiple distinct fake domains
  hosts=google.com,vimeo.com,amazon.com

]]

-- Upstream API compatibility check
-- These functions must be provided by zapret-lib.lua and zapret-antidpi.lua
do
    local required = {
        "DLOG", "resolve_range", "genhost", "direction_check", "payload_check",
        "replay_first", "replay_drop", "replay_drop_set",
        "rawsend_payload_segmented", "rawsend_opts_base", "rawsend_opts",
        "reconstruct_opts", "blob_or_def", "direction_cutoff_opposite",
        "hostfakesplit"
    }
    local missing = {}
    for _, name in ipairs(required) do
        if not _G[name] then
            table.insert(missing, name)
        end
    end
    if #missing > 0 then
        local msg = "zapret-multishake.lua: SKIPPED - missing upstream functions: " .. table.concat(missing, ", ")
        if DLOG then DLOG(msg) else print(msg) end
        return
    end
    -- Use instance_cutoff_shim if available, fallback to instance_cutoff
    if not _G["instance_cutoff_shim"] then
        if _G["instance_cutoff"] then
            instance_cutoff_shim = function(ctx, desync) instance_cutoff(ctx) end
        else
            instance_cutoff_shim = function() end
        end
    end
end


-- ============================================================================
-- HOSTFAKESPLIT_MULTI - multiple fakes with different domains
-- ============================================================================

--[[
hostfakesplit_multi - send multiple different fake SNIs

Sends several fakes across different domains instead of a single fake host
to induce DPI classification failure.

standard args : direction, payload, fooling, ip_id, rawsend, reconstruct
arg : hosts=<str> - comma-separated domain list: google.com,vimeo.com,amazon.com
arg : midhost=<posmarker>
arg : nodrop
]]
function hostfakesplit_multi(ctx, desync)
    if not desync.dis.tcp then
        instance_cutoff_shim(ctx, desync)
        return
    end
    direction_cutoff_opposite(ctx, desync)
    local data = blob_or_def(desync, desync.arg.blob) or desync.reasm_data or desync.dis.payload
    if #data > 0 and direction_check(desync) and payload_check(desync) then
        if replay_first(desync) then
            local pos = resolve_range(data, desync.l7payload, "host,endhost-1", true)
            if pos then
                if b_debug then DLOG("hostfakesplit_multi: resolved host range: "..table.concat(zero_based_pos(pos), " ")) end

                local sni_len = pos[2] - pos[1] + 1

                -- parse host list
                local hosts = {}
                local hosts_str = desync.arg.hosts or "google.com,vimeo.com,amazon.com"
                for host in string.gmatch(hosts_str, "([^,]+)") do
                    table.insert(hosts, host)
                end

                local opts_orig = {rawsend = rawsend_opts_base(desync), reconstruct = {}, ipfrag = {}, ipid = desync.arg, fooling = {tcp_ts_up = desync.arg.tcp_ts_up}}
                local opts_fake = {rawsend = rawsend_opts(desync), reconstruct = reconstruct_opts(desync), ipfrag = {}, ipid = desync.arg, fooling = desync.arg}

                local part

                -- before host
                part = string.sub(data, 1, pos[1] - 1)
                if b_debug then DLOG("hostfakesplit_multi: sending before_host") end
                if not rawsend_payload_segmented(desync, part, 0, opts_orig) then return VERDICT_PASS end

                -- fakes BEFORE real SNI
                for i, host in ipairs(hosts) do
                    local fakehost = genhost(sni_len, host)
                    if b_debug then DLOG("hostfakesplit_multi: sending fake"..i.." ("..host..")") end
                    if not rawsend_payload_segmented(desync, fakehost, pos[1] - 1, opts_fake) then return VERDICT_PASS end
                end

                -- real host
                local midhost
                if desync.arg.midhost then
                    midhost = resolve_pos(data, desync.l7payload, desync.arg.midhost)
                    if midhost and (midhost <= pos[1] or midhost > pos[2]) then
                        midhost = nil
                    end
                end

                if midhost then
                    part = string.sub(data, pos[1], midhost - 1)
                    if not rawsend_payload_segmented(desync, part, pos[1] - 1, opts_orig) then return VERDICT_PASS end
                    part = string.sub(data, midhost, pos[2])
                    if not rawsend_payload_segmented(desync, part, midhost - 1, opts_orig) then return VERDICT_PASS end
                else
                    part = string.sub(data, pos[1], pos[2])
                    if not rawsend_payload_segmented(desync, part, pos[1] - 1, opts_orig) then return VERDICT_PASS end
                end

                -- after host
                part = string.sub(data, pos[2] + 1)
                if not rawsend_payload_segmented(desync, part, pos[2], opts_orig) then return VERDICT_PASS end

                replay_drop_set(desync)
                return desync.arg.nodrop and VERDICT_PASS or VERDICT_DROP
            else
                DLOG("hostfakesplit_multi: host range cannot be resolved")
            end
        else
            DLOG("hostfakesplit_multi: not acting on further replay pieces")
        end
        if replay_drop(desync) then
            return desync.arg.nodrop and VERDICT_PASS or VERDICT_DROP
        end
    end
end


DLOG("zapret-multishake.lua loaded")
