--[[ koshim/container.lua — WidgetContainer и CenterContainer в объёме
main.lua: extend/new, table.insert(container, widget) (контейнер — список
детей), covers_fullscreen. Рендера KOReader (paintTo/буферы) нет: контейнер
делегирует paint/handle_tap/handle_key детям снизу вверх — этого хватает
для связи CenterContainer -> Menu из renderMenu(). ]]
local oop = require("koshim.oop")

local WidgetContainer = oop.extend(nil, {})

function WidgetContainer:paint()
    for _, w in ipairs(self) do
        if w.paint then w:paint() end
    end
end

function WidgetContainer:handle_tap(x, y)
    for i = #self, 1, -1 do
        local w = self[i]
        if w.handle_tap and w:handle_tap(x, y) then return true end
    end
    return false
end

function WidgetContainer:handle_key(key)
    for i = #self, 1, -1 do
        local w = self[i]
        if w.handle_key and w:handle_key(key) then return true end
    end
    return false
end

local CenterContainer = WidgetContainer:extend{ covers_fullscreen = true }

return { widgetcontainer = WidgetContainer, centercontainer = CenterContainer }
