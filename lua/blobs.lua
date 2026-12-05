local log = DLOG or print

-- шаблон
local blobs = {
	ACTIVE_DISCORD   = "ACTIVE_DISCORD_UDP.bin",
	ACTIVE_GAME      = "ACTIVE_GAME_UDP.bin",
	quic_4pda        = "quic_initial_4pda_to.bin",
	quic_5ka         = "quic_initial_5ka_ru.bin",
	quic_google      = "quic_initial_www_google_com.bin",
	quic_google2     = "quic_initial_www_google_com_2.bin",
	quic_google3     = "quic_initial_www_google_com_3.bin",
	quic_lemana      = "quic_initial_lemana_pro.bin",
	quic_rutube      = "quic_initial_rutube_ru.bin",
	quic_steam_chat  = "quic_initial_steam_chat_com.bin",
	quic_steamcomm   = "quic_initial_steamcommunity_com.bin",
	quic_steamstatic = "quic_initial_steamstatic_com.bin",
	quic_tencent     = "quic_initial_tencent_com.bin",
	stun             = "stun.bin",
	stun2            = "stun2.bin",
	tls_4pda         = "tls_clienthello_4pda_to.bin",
	tls_5ka          = "tls_clienthello_5ka_ru.bin",
	tls_awswaf       = "tls_clienthello_awswaf_com.bin",
	tls_firpo        = "tls_clienthello_firpo_ru.bin",
	tls_google       = "tls_clienthello_www_google_com.bin",
	tls_google2      = "tls_clienthello_www_google_com_2.bin",
	tls_google3      = "tls_clienthello_www_google_com_3.bin",
	tls_onetrust     = "tls_clienthello_max_ru.bin",
	tls_retext       = "tls_clienthello_retext_ai.bin",
	tls_sferum       = "tls_clienthello_www_sferum_ru.bin",
	tls_sochi_park   = "tls_clienthello_sochi_park.bin",
	tls_steam_chat   = "tls_clienthello_steam_chat_com.bin",
	tls_steamstatic  = "tls_clienthello_steamstatic_com.bin",
	tls_teamspeak    = "tls_clienthello_teamspeak_com.bin",
}

local folders = { "", "bin/" }
local exedir = os.getenv("EXEDIR") 
if exedir and exedir ~= "" then
    table.insert(folders, exedir .. "/")
    table.insert(folders, exedir .. "/bin/")
end

local function load(file)
    local errors = {}

    for _, folder in ipairs(folders) do
        local path = folder .. file
        local f, err = io.open(path, "rb")

        if f then
            local data, read_error = f:read("*a")
            f:close()

            if not data then
                return nil, path .. ": " .. tostring(read_error)
            end
            return data, path
        end

        table.insert(errors, tostring(err))
    end

    return nil, table.concat(errors, "; ")
end

local names = {}
for name in pairs(blobs) do
    table.insert(names, name)
end
table.sort(names)

local count = 0
local problems = {}

for _, name in ipairs(names) do
    local data, path = load(blobs[name])

    if not data then
        table.insert(problems, name .. " : " .. path)
    elseif data == "" then
        table.insert(problems, name .. " : " .. path .. " is empty")
    else
        if _G[name] ~= nil then
            log("blobs.lua: WARNING: '" .. name .. "' already exists and will be overwritten") -- если переменная (например tls_google) уже была задана 2 раза,
        end                                                                                    -- то скрипт заменит последнее ее содержимое фейком из указанного файла

        _G[name] = data
        count = count + 1
        log("blobs.lua: " .. name .. " = " .. path .. " (" .. #data .. " bytes)")
    end
end

if #problems > 0 then
    error("blobs.lua: " .. #problems .. " of " .. #names .. " blobs failed:\n  " ..
        table.concat(problems, "\n  "), 0)
end

log("blobs.lua: " .. count .. " blobs loaded")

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
        local key = keys[math.random(1, #keys)]

        print("new blob")
        print(key)

        return key
    end
end
