math.randomseed(os.time())

-- FAKE SWITCH
-- desync функция, которая меняет TLS-фейки каждые n раз
--
-- mode        : режим работы
-- max_repeats : максимальное количество повторов одного фейка
-- repeats     : повтор отправления одного фейка
-- pattern     : заполнение фейковых частей блобом
-- tcp_ts      : смещение timestamp
-- ip_id       : идентификация пакета для сборки из фрагментов

local switch_sessions = setmetatable({}, { __mode = "k" })
function fake_switch(ctx, desync)
    if desync.l7proto ~= "tls" then
        return VERDICT_PASS
    end

    local session = switch_sessions[ctx]
    if not session then
        session = { repeats = 0, blob = random_blob() }
        switch_sessions[ctx] = session
    end

    local mode = (desync.arg.mode and desync.arg.mode ~= "") and tostring(desync.arg.mode) or "fakedsplit"
    local max_repeats = tonumber(desync.arg.max_repeats) or 256
    local repeats = desync.arg.repeats and tostring(desync.arg.repeats) or "8"
    local pattern = desync.arg.pattern and tostring(desync.arg.pattern) or "0x00"
    local tcp_ts = desync.arg.tcp_ts and tostring(desync.arg.tcp_ts) or "-600000"
    local ip_id = desync.arg.ip_id and tostring(desync.arg.ip_id) or "zero"

    session.repeats = session.repeats + 1
    if session.repeats >= max_repeats then
        session.repeats = 0

        local next_blob
        repeat
            next_blob = random_blob()
        until next_blob ~= session.blob

        session.blob = next_blob
    end

    desync.cur_blob = _G[session.blob]

    desync.arg = {
        blob = session.blob,
        repeats = repeats,
        tcp_ts = tcp_ts,
        ip_id = ip_id
    }
    local v_fake = fake(ctx, desync)

    if mode == "fake" then
        return v_fake
    end

    desync.arg = {
        pattern = pattern,
        repeats = repeats,
        tcp_ts = tcp_ts,
        ip_id = ip_id
    }
    local v_split = fakedsplit(ctx, desync)

    return verdict_aggregate(v_fake, v_split)
end

function random_blob()
    local keys = {}
    for key, _ in pairs(blobs) do
        if key ~= "active_discord" and key ~= "active_game" and key ~= "stun" and key ~= "stun2" and key:match("^tls_") then
            table.insert(keys, key)
        end
    end

    if #keys > 0 then
        return keys[math.random(1, #keys)]
    end
end
