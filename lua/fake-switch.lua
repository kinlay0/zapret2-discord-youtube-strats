-- FAKE SWITCH
-- desync функция, которая меняет TLS-фейки каждые n раз
-- mode        : режим работы (fake, fakedsplit, по умолчанию fakedsplit)
-- max_repeats : через сколько ClientHello менять фейк (по умолчанию 256, минимум 1)
-- repeats     : количество повторов отправки фейка (по умолчанию 8)
-- pattern     : заполнение фейковых частей для mode=fakedsplit (по умолчанию 0x00)
-- tcp_ts      : смещение timestamp
-- ip_id       : идентификация пакета для сборки из фрагментов
-- пример --lua-desync=fake_switch:mode=fake:max_repeats=64:repeats=8:tls_mod=rnd,dupsid:tcp_ts=-600000:ip_id=zero

math.randomseed(os.time()) -- welp...

local switch_sessions = {}
local cached_keys
local random_blob

function fake_switch(ctx, desync)
    if not desync.outgoing or desync.l7payload ~= "tls_client_hello" then
        return VERDICT_PASS
    end

    local inst = desync.func_instance or "default"
    local session = switch_sessions[inst]
    if not session then
        session = { repeats = 0, blob = random_blob() }
        if not session.blob and DLOG then
            DLOG("fake_switch[" .. inst .. "] no valid TLS blobs") -- в --debug например пишет [fake_switch_3_1] 
        end                                                        -- это (профиль 3, вызов 1) если нет tls фейков
        switch_sessions[inst] = session
    end

    if not session.blob then
        return VERDICT_PASS
    end

    local old_arg = desync.arg or {}
    local mode = (old_arg.mode and old_arg.mode ~= "") and tostring(old_arg.mode) or "fakedsplit"
    local max_repeats = tonumber(old_arg.max_repeats) or 256
    if max_repeats < 1 then
        max_repeats = 1
    end
    local repeats = old_arg.repeats and tostring(old_arg.repeats) or "8"
    local pattern = old_arg.pattern and tostring(old_arg.pattern) or "0x00"
    local tls_mod = old_arg.tls_mod and tostring(old_arg.tls_mod) or nil
    local tcp_ts = old_arg.tcp_ts and tostring(old_arg.tcp_ts) or "-600000"
    local ip_id = old_arg.ip_id and tostring(old_arg.ip_id) or "zero"

    -- считаем только первый пакет
    if replay_first(desync) then
        session.repeats = session.repeats + 1
        if session.repeats >= max_repeats then
            session.repeats = 0
            session.blob = random_blob(session.blob)
        end
    end

    desync.arg = {
        blob = session.blob,
        repeats = repeats,
        tls_mod = tls_mod,
        tcp_ts = tcp_ts,
        ip_id = ip_id
    }
    local v_fake = fake(ctx, desync)

    if mode == "fake" then
        desync.arg = old_arg
        return v_fake
    end

    -- без blob для fakedsplit
    desync.arg = {
        pattern = pattern,
        repeats = repeats,
        tcp_ts = tcp_ts,
        ip_id = ip_id
    }
    local v_split = fakedsplit(ctx, desync)

    desync.arg = old_arg
    return verdict_aggregate(v_fake, v_split)
end

function random_blob(exclude)
    if not cached_keys then
        cached_keys = {}
        -- tls фейки из _G
        for key, val in pairs(_G) do
            if key:match("^tls_") and type(val) == "string" and #val >= 6 and val:byte(1) == 0x16 and val:byte(2) == 0x03 and val:byte(6) == 0x01 then
                table.insert(cached_keys, key)
            end
        end
    end

    if #cached_keys <= 1 then
        return cached_keys[1]
    end

    local next_blob
    repeat
        next_blob = cached_keys[math.random(1, #cached_keys)]
    until next_blob ~= exclude
    return next_blob
end
