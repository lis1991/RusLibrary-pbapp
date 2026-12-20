--[[
main.lua — стартовый файл модуля «WB Книги» (Rus.Library).

Контракт модуля (см. settings.lua): возвращает дескриптор
{ name, title, init?, show }. Клиент и экраны — WBBooksClient.lua /
WBBooksMenu.lua (шлюз /api/wb-api, источник — комплект исследования
«Book services API» 2026-12-20, см. BOOK_SERVICES_API.md).
]]
local M = {
    name = "wb_books",
    title = "WB Книги",

    show = function()
        return require("WBBooksMenu").show{}
    end,
}

return M
