--[[ koshim/trapper.lua — Trapper в объёме main.lua: wrap / info / reset.
(Только эти три метода используются — проверено grep по всей 3833-строке.)

KOReader Trapper гоняет колбэк в корутине и через yield показывает
виджеты; мы делаем то же самое: wrap запускает корутину, info внутри —
yield, по которому koshim рисует сообщение-«прогресс» и сразу продолжает
(Trapper:confirm/dismissable в main.lua не используются, так что
синхронизация идёт одним потоком с перерисовкой статуса на каждом шаге).
Вне wrap info просто рисует сообщение. Ошибка внутри колбэка — сообщение
на экране (KOReader тоже показывает ошибку обёртки). ]]
local Trapper = { _co = nil }
local _uim -- инжект из init.lua (циклические require через preload)

function Trapper:set_uim(m) _uim = m end

local function show_info(text, timeout)
    local InfoMessage = require("koshim.infomessage")
    _uim:show(InfoMessage:new{ text = text, timeout = timeout })
end

function Trapper:wrap(callback)
    if self._co then
        -- вложенный wrap (в main.lua его нет — подстраховка): без корутины
        return callback()
    end
    local co = coroutine.create(callback)
    self._co = co
    local ok, yielded = coroutine.resume(co)
    while coroutine.status(co) == "suspended" do
        if type(yielded) == "table" and yielded.kind == "info" then
            show_info(yielded.text, yielded.timeout)
        else
            -- неизвестный yield — не зависаем, показываем как есть
            show_info(tostring(yielded), nil)
        end
        ok, yielded = coroutine.resume(co)
    end
    self._co = nil
    if not ok then
        show_info("Ошибка: " .. tostring(yielded), 10)
    end
end

function Trapper:info(text, timeout)
    local co = coroutine.running()
    if co and co == self._co then
        -- внутри wrap: передать управление обёртке (нарисовать и продолжить)
        return coroutine.yield({ kind = "info", text = text, timeout = timeout })
    end
    show_info(text, timeout)
    return true
end

function Trapper:reset()
    self._co = nil
end

return Trapper
