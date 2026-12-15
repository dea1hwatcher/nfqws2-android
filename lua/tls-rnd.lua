-- Precomputed randomized fake TLS ClientHello blob for tr_vodafone.conf.
-- Kept in LUA_DIR so --lua-init=@$LUA_DIR/tls-rnd.lua passes conf_trusted_paths_ok.
if type(tls_mod) == "function" and fake_default_tls then
	tls_rnd = tls_mod(fake_default_tls, "rnd")
end
