--[[ koshim/networkmgr.lua — NetworkMgr в объёме main.lua:
isConnected() + runWhenConnected(callback).

NET_CONNECTED (0x0F00) — битовая маска «есть линк» (так же ориентируется
KOReader: QueryNetwork() & NET_CONNECTED); без bit-библиотеки:
(st >> 8) & 0xF  ==  math.floor(st / 256) % 16.

runWhenConnected: на прошивке 6.x NetConnect(NULL) блокирующий и модальный
(системный диалог Wi-Fi сама показывает прошивка) — пробуем подключиться
сразу; не вышло — честное сообщение. Отличие от KOReader: он умеет ждать
включения сети асинхронно, у хоста нет такого фонового режима. ]]
local host = require("host")

local M = {}

local connecting = false -- попытка подключения идёт (общий привратник)
local waiters = {}       -- колбэки, ждущие результата этой попытки

local function connected()
    local st = host.net_status()
    return type(st) == "number" and math.floor(st / 256) % 16 ~= 0
end

function M.isConnected() return connected() end

function M.runWhenConnected(a, b)
    -- Стиль вызова: runWhenConnected(fn) ИЛИ runWhenConnected(self, fn)
    -- (двоеточием — от KOReader-совместимых вызовов main.lua). При точечном
    -- объявлении функции колон-вызов класть в callback саму таблицу модуля:
    -- «attempt to call local 'callback' (a table value)», networkmgr.lua:30 —
    -- сеть поднималась (net_connect() OK), а действие после него терялось.
    local callback = type(a) == "function" and a or b
    if type(callback) ~= "function" then
        local UIM = require("koshim.uimanager")
        local InfoMessage = require("koshim.infomessage")
        UIM:show(InfoMessage:new{
            text = "Внутренняя ошибка: сетевой колбэк не функция",
            timeout = 4,
        })
        return
    end
    if connected() then
        callback()
        return
    end
    -- Общий привратник (принцип InkToday NetworkGate, сравнение c4): пока
    -- попытка подключения идёт, остальные ждущие встают в очередь и получают
    -- результат ОДНОЙ попытки — не дёргают net_connect повторно (на прошивке
    -- он блокирующий и модальный: параллельные вызовы давали несколько
    -- диалогов подряд, а последний вызвавший перезаписывал результат).
    waiters[#waiters + 1] = callback
    if connecting then return end
    connecting = true
    local rc = host.net_connect()
    connecting = false
    local ok = rc == 0
    -- перепроверка перед отказом: прошивка могла поднять сеть, вернув не-ноль
    -- (InkToday: «the firmware may never answer yet Wi-Fi can be up by now»)
    if not ok then ok = connected() end
    local list = waiters
    waiters = {}
    for _, cb in ipairs(list) do
        if ok then
            cb()
        else
            local UIM = require("koshim.uimanager")
            local InfoMessage = require("koshim.infomessage")
            UIM:show(InfoMessage:new{
                text = "Wi-Fi недоступен.\n\nВключите Wi-Fi в настройках читалки "
                    .. "и повторите операцию.",
                timeout = 6,
            })
        end
    end
end

return M
