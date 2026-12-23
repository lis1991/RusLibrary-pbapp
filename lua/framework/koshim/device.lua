--[[ koshim/device.lua — require("device").screen в объёме main.lua:
getSize()/getWidth()/getHeight() (размеры из host.*). scaleByDPI —
тождество (KOReader масштабирует им размеры виджетов под DPI; у нас
шрифты и отступы уже подбираются под экран в ui.lua). ]]
local host = require("host")

local screen = {}
screen.dpi = 300

function screen.getSize()
    return { w = host.screen_width(), h = host.screen_height() }
end

function screen.getWidth() return host.screen_width() end
function screen.getHeight() return host.screen_height() end
function screen.scaleByDPI(v) return v end

return {
    screen = screen,
    isPocketBook = true,
}
