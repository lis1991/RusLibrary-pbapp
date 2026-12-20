--[[
main.lua — стартовый файл модуля «ЛитРес» (Rus.Library).

Контракт модуля (см. settings.lua): возвращает дескриптор
{ name, title, init?, show }. Клиент и экраны — LitresClient.lua /
LitresMenu.lua (foundation JSON API, источник — комплект исследования
«Book services API» 2026-12-20, см. BOOK_SERVICES_API.md).
]]
local M = {
    name = "litres",
    title = "ЛитРес",

    show = function()
        return require("LitresMenu").show{}
    end,
}

return M
