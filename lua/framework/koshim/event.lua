--[[ koshim/event.lua — ui/event в объёме «просто требует main.lua»:
в main.lua локальная Event нигде не используется (проверено grep).
Оставляем минимальный класс, чтобы require проходил и на будущее. ]]
local Event = {}
Event.__index = Event

function Event.new(cls, o)
    o = o or {}
    setmetatable(o, Event)
    return o
end

return setmetatable(Event, { __call = function(c, o) return Event.new(c, o) end })
