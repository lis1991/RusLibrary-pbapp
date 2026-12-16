--[[ koshim/uimanager.lua — UIManager в объёме, который трогает main.lua:
UIManager:show(widget), UIManager:close(widget), UIManager:scheduleIn.

Отличия от KOReader (сознательные, e-ink-хост без композитора):
  - show рисует виджет СРАЗУ (нет цикла перерисовки);
  - close НЕ перерисовывает сразу, а помечает экран «грязным» — кадр
    уходит один раз в конце события ввода (UIM:flush() из app.lua).
    Иначе плагиновая связка «close(меню) → show(новое меню)» давала
    два e-ink-обновления подряд, и между ними на секунду мелькал
    промежуточный экран (домашний или предыдущее меню);
  - «транзитные» виджеты (InfoMessage) не копятся в стеке: новое сообщение
    заменяет предыдущее, пока не встретится несменяемый (меню, диалог) —
    иначе синхронизация с 30+ Trapper:info раздула бы стек;
  - scheduleIn ставит таймер ПРОШИВКИ на ближайший дедлайн (host.set_timer
    = SetHardTimer через dlsym, тик приходит в app.on_timer): InfoMessage
    с timeout действительно закрывается сам через 3–5 с. На прошивках без
    SetHardTimer — прежняя семантика: таймеры доедают ближайшее событие
    ввода (это видно в журнале строкой «SetHardTimer: …»).
Экран рисуют сами виджеты через ui.lua/host.* — см. koshim/menu.lua и др. ]]
local host = require("host")
local refresh = require("koshim.refresh")

local UIM = {
    _stack = {},   -- виджеты; последний — верхний и активный
    _timers = {},  -- { { at = time, fn } }
    paint_home = nil, -- колбэк из app.lua: перерисовать домашний экран
    _dirty = false,   -- close() без последовавшей отрисовки: кадр нужен
    _dirty_serial = 0, -- refresh.serial() на момент close()
}

local function repaint()
    local top = UIM._stack[#UIM._stack]
    if top and top.paint then
        top:paint()
    elseif UIM.paint_home then
        UIM.paint_home()
    end
end

function UIM:show(widget)
    -- повторный show того же виджета = просто перерисовать (KOReader
    -- допускает дубли в стеке, но нам дубли не нужны)
    for _, w in ipairs(self._stack) do
        if w == widget then
            if widget.paint then widget:paint() end
            self._dirty = false
            return
        end
    end
    if widget._transient then
        while #self._stack > 0 and self._stack[#self._stack]._transient do
            table.remove(self._stack)
        end
    end
    self._stack[#self._stack + 1] = widget
    if widget.paint then widget:paint() end
    self._dirty = false -- экран уже показывает новый виджет, кадр не нужен
    if widget.timeout then
        self:scheduleIn(widget.timeout, function() self:close(widget) end)
    end
end

function UIM:close(widget)
    for i = #self._stack, 1, -1 do
        if self._stack[i] == widget then
            table.remove(self._stack, i)
            break
        end
    end
    -- перерисовка откладывается до конца события (UIM:flush): если close
    -- был частью связки close->show, кадр рисует show, а не подложка
    self._dirty_serial = refresh.serial()
    self._dirty = true
end

function UIM:close_all()
    self._stack = {}
    self._timers = {}
    self._dirty_serial = refresh.serial()
    self._dirty = true
end

-- Один кадр на событие ввода: вызывается app.lua в конце handle_tap/
-- handle_key. Рисуем подложку, только если после close() ничего нового
-- на экран не ушло (иначе кадр уже есть и повтор лишь мигнёт).
function UIM:flush()
    if not self._dirty then return end
    self._dirty = false
    if refresh.serial() ~= self._dirty_serial then return end
    repaint()
end

function UIM:top() return self._stack[#self._stack] end
function UIM:empty() return #self._stack == 0 end

function UIM:scheduleIn(seconds, fn)
    self._timers[#self._timers + 1] =
        { at = host.time() + math.max(0, tonumber(seconds) or 0), fn = fn }
    self:arm_host_timer()
end

--[[ Одноразовый таймер прошивки на ближайший дедлайн. host.time() имеет
секундное разрешение, SetHardTimer — миллисекунды: тик приходит с точностью
до мс, но созревшим таймер считается по секундам (закрытие может запоздать
до ~1 с — для InfoMessage с timeout 3–5 с это незаметно). Порог 100 мс не
даёт устройству крутиться на таймерах «вхолостую». Если host.set_timer
нет (смок-мок, прошивка без SetHardTimer) — прежнее поведение: дедлайны
выполняются на ближайшем событии ввода (UIM:on_tap/on_key -> tick). ]]
function UIM:arm_host_timer()
    if not host.set_timer then return end -- смок-мок / прошивка без таймеров
    local nearest = nil
    for _, t in ipairs(self._timers) do
        if not nearest or t.at < nearest then nearest = t.at end
    end
    local dt = nearest and (nearest - host.time()) or nil
    if dt and dt > 0 then
        host.set_timer(math.max(100, math.floor(dt * 1000)))
    end
end

-- Вызывается app.lua на каждом событии inkview (on_tap/on_key) и из тика
-- таймера прошивки (app.on_timer).
function UIM:tick()
    if #self._timers == 0 then return end
    local now, rest, fired = host.time(), {}, false
    for _, t in ipairs(self._timers) do
        if t.at <= now then pcall(t.fn); fired = true else rest[#rest + 1] = t end
    end
    self._timers = rest
    -- остались будущие дедлайны — таймер прошивки нужно переarm-ить
    if fired or #rest > 0 then self:arm_host_timer() end
end

function UIM:on_tap(x, y)
    self:tick()
    local top = self._stack[#self._stack]
    if top and top.handle_tap then return not not top:handle_tap(x, y) end
    return false
end

function UIM:on_key(key)
    self:tick()
    local top = self._stack[#self._stack]
    if top and top.handle_key then return not not top:handle_key(key) end
    return false
end

return UIM
