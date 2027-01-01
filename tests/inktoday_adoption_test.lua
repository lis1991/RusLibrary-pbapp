--[[
inktoday_adoption_test.lua — тесты внедрённых принципов InkToday
(сравнение scripts/compare в проекте Программа-Rus.Library-для-pocketbook,
2027-01-01; никакого переноса кода — только принципы):

  1. framework/atomicfile: атомарная запись (.part -> fsync -> rename),
     чистка остатков, восстановление .old после обрыва между rename,
     эквивалентность содержимого при перезаписи.
     (Обрыв ПРОЦЕССА проверен kill-тестом c1: наивная 8/60 битых, атомарная 0/60.)
  2. koshim/networkmgr: общий привратник — одна попытка net_connect на всех
     ждущих, перепроверка net_status перед отказом, все ждущие получают ответ.
  3. AuthorTodayClient 429: лимит узнаётся из тела ответа (rateLimit/period/
     retryAfter), короткое окно — ожидание и повтор, окно >60 с — честный
     отказ сразу (без парковки запроса).
  4. ATUtils.SAME_PLACE_EPS = 0.02 — гистерезис «та же позиция» в
     syncReadingStatus (было 0.005: дрожание пересчёта пагинации гоняло
     «шумовые» отправки, сценарий 3% из сравнения c7).

Запуск: luajit tests/inktoday_adoption_test.lua
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;"
    .. root .. "/lua/modules/author_today/?.lua;" .. package.path

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then
        passed = passed + 1
        print("  ok  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (extra and ("   [" .. tostring(extra) .. "]") or ""))
    end
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

-- ---------------------------------------------------------------
-- 1. atomicfile
-- ---------------------------------------------------------------
print("-- atomicfile")
do
    local atomicfile = require("atomicfile")
    local dir = "/tmp/rl_adoption_test"
    os.execute("rm -rf '" .. dir .. "'")
    os.execute("mkdir -p '" .. dir .. "'")
    local path = dir .. "/state.json"

    local big1 = string.rep("A", 200 * 1024)
    local big2 = string.rep("B", 200 * 1024)
    local ok1 = atomicfile.write(path, big1)
    check("write: первая запись успешна", ok1 == true)
    check("write: содержимое целиком", readFile(path) == big1)
    check("write: .part не остался", readFile(path .. ".part") == nil)
    check("write: .old не остался", readFile(path .. ".old") == nil)

    local ok2 = atomicfile.write(path, big2)
    check("write: перезапись успешна", ok2 == true and readFile(path) == big2)

    -- обрыв между rename: старый path ещё не тронут, .part уже цел —
    -- следующий write обязан начать с чистого состояния
    local ok3 = atomicfile.write(path .. ".part", "partial")
    ok3 = ok3 and atomicfile.write(path, big1)
    check("write: мусорный .part переживает следующий вызов", ok3 and readFile(path) == big1)

    -- обрыв МЕЖДУ rename: path нет (ушёл в .old), .old есть —
    -- следующий write восстанавливает старое содержимое и пишет новое
    os.remove(path)
    local f = io.open(path .. ".old", "wb"); f:write(big1); f:close()
    local ok4 = atomicfile.write(path, big2)
    check("write: восстановление .old после обрыва обмена",
        ok4 and readFile(path) == big2 and readFile(path .. ".old") == nil)

    check("write: отказ на пустом пути", atomicfile.write("", "x") == false)
    check("write: отказ на не-строке", atomicfile.write(path, 42) == false)
end

-- ---------------------------------------------------------------
-- 2. networkmgr: общий привратник
-- ---------------------------------------------------------------
print("-- networkmgr")
do
    -- мок host ДО загрузки networkmgr (она захватывает require("host"))
    local calls = { connect = 0, status_seq = {} }
    local state = { online = false, connect_rc = 0 }
    local mockhost = {
        net_status = function()
            if state.online then return 0x0F00 end
            return 0
        end,
        net_connect = function()
            calls.connect = calls.connect + 1
            state.online = state.online_after -- сеть могла подняться и при rc!=0
            return state.connect_rc
        end,
        log = function() end,
        update = function() end,
    }
    package.loaded["host"] = mockhost
    -- путь отказа рисует сообщение: в тесте заглушка (в приложении — UIM)
    package.loaded["koshim.uimanager"] = { show = function() end }
    local networkmgr = require("koshim.networkmgr")

    -- 1) сеть уже есть: callback сразу, net_connect не зовётся
    state.online = true
    local ran = false
    networkmgr.runWhenConnected(function() ran = true end)
    check("gate: сеть есть — callback сразу, без connect", ran and calls.connect == 0)

    -- 2) сети нет: connect успешен — callback после одной попытки
    state.online = false
    state.connect_rc = 0
    state.online_after = true
    ran = false
    networkmgr.runWhenConnected(function() ran = true end)
    check("gate: connect ok — callback выполнен", ran and calls.connect == 1)

    -- 3) два ждущих — одна попытка подключения (перезаписанный результат
    --    прошивки больше не теряется: очередь получает ответ общей попытки)
    state.online = false
    state.connect_rc = 0
    local n1, n2 = false, false
    networkmgr.runWhenConnected(function() n1 = true end)
    networkmgr.runWhenConnected(function() n2 = true end) -- в очередь к текущей попытке
    check("gate: 2 ждущих — 1 попытка net_connect", n1 and n2 and calls.connect == 2)
        -- 2 = 1 (п.2) + 1 общая на пару, не 3

    -- 4) connect вернул не-ноль, но сеть уже поднята — перепроверка спасает
    state.online = false
    state.connect_rc = 1 -- прошивка «отказала»
    state.online_after = true -- ...но Wi-Fi поднялся параллельно
    ran = false
    networkmgr.runWhenConnected(function() ran = true end)
    check("gate: rc!=0, но сеть поднята — перепроверка net_status спасает", ran)

    -- 5) сети нет и после перепроверки: callback НЕ выполняется (сообщение)
    state.online = false
    state.connect_rc = 1
    state.online_after = false -- и параллельно не поднялась
    ran = false
    local ok_pcall = pcall(networkmgr.runWhenConnected, function() ran = true end)
    check("gate: сети нет — callback не выполнен, ошибки нет",
        ok_pcall and not ran and calls.connect >= 3)

    package.loaded["host"] = nil
    package.loaded["koshim.networkmgr"] = nil
end

-- ---------------------------------------------------------------
-- 3. SAME_PLACE_EPS
-- ---------------------------------------------------------------
print("-- same place epsilon")
do
    local ATUtils = require("ATUtils")
    check("SAME_PLACE_EPS = 0.02", ATUtils.SAME_PLACE_EPS == 0.02)
    check("SAME_PLACE_EPS: отсекает дрожание (<5%) и пропускает чтение (>=1%)",
        ATUtils.SAME_PLACE_EPS >= 0.01 and ATUtils.SAME_PLACE_EPS < 0.05)
    local src = readFile(root .. "/lua/modules/author_today/author_today.lua") or ""
    check("syncReadingStatus использует константу, а не литерал 0.005",
        src:find("SAME_PLACE_EPS", 1, true) ~= nil
        and src:find("<= 0%.005", 1) == nil and src:find("< 0%.005", 1) == nil)
end

-- ---------------------------------------------------------------
-- 4. 429-дисциплина клиента
-- ---------------------------------------------------------------
print("-- 429 rate limit")
do
    -- мок ssl.https ДО загрузки клиента (модуль захватывает require в upvalue)
    local script = 0
    local answers = {}
    local mockhttps = {
        request = function(req)
            script = script + 1
            local a = answers[script] or { status = 200, body = "{}" }
            if a.body and req.sink then
                req.sink(a.body)
                req.sink(nil) -- EOF, как ltn12.pump
            end
            return 1, a.status, a.headers or {}
        end,
    }
    -- шимы ltn12/socketutil/... — как в smoke_test: mock host + preload.install
    package.loaded["host"] = { log = function() end, update = function() end,
        sleep = function() end } -- шим ffi/util.sleep зовёт host.sleep
    local preload = require("shim.preload")
    preload.install()
    package.loaded["ssl.https"] = mockhttps -- поверх шима: наш детерминированный сервер
    local Client = require("AuthorTodayClient")
    Client.cookies = {} -- не трогать файл cookie-jar в тесте
    local URL = "https://api.author.today/v1/work/707735/details"
    local KEY = "/v1/work/{id}/details"

    -- 1) 429 с коротким окном: ждём retryAfter и повторяем — 2 вызова, успех
    script = 0
    answers = { { status = 429, body = '{"code":"RateLimited","rateLimit":30,"period":"Minute","retryAfter":1}' },
                { status = 200, body = '{"data":1}' } }
    local r = Client:performRequest({ url = URL })
    check("429: короткое окно — повтор после серверной паузы, статус 200",
        r.status == 200 and script == 2)
    -- 2) окно больше минуты: честный отказ сразу, без парковки запроса
    script = 0
    answers = { { status = 429, body = '{"rateLimit":5,"period":"Hour","retryAfter":3600}' } }
    r = Client:performRequest({ url = URL })
    check("429: окно >60с — отказ без ретраев (1 вызов)",
        r.ok == false and r.status == 429 and script == 1
        and (r.error or ""):find("Слишком много") ~= nil)
    local untilTs = Client._blockedUntil and Client._blockedUntil[KEY]
    check("429: эндпоинт запомнен в blockUntil (now+3600с)",
        untilTs ~= nil and math.abs(untilTs - (os.time() + 3600)) <= 5)

    -- 3) blockUntil с коротким остатком: запрос ждёт и проходит
    script = 0
    answers = { { status = 200, body = '{"data":2}' } }
    Client._blockedUntil = { [KEY] = os.time() + 1 }
    r = Client:performRequest({ url = URL })
    check("429: короткий blockUntil — дожидаемся и идём", r.status == 200 and script == 1)

    -- 4) blockUntil длинный: отказ ДО вызова сети
    script = 0
    Client._blockedUntil = { [KEY] = os.time() + 3600 }
    r = Client:performRequest({ url = URL })
    check("429: длинный blockUntil — отказ без вызова сети",
        r.ok == false and script == 0)

    Client._blockedUntil = nil
    package.loaded["ssl.https"] = nil
    package.loaded["AuthorTodayClient"] = nil
    package.loaded["host"] = nil
    package.loaded["shim.preload"] = nil
end

print(("Итого: %d ok, %d fail"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
