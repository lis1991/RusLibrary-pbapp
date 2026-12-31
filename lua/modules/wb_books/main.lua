--[[
main.lua — стартовый файл модуля «WB Книги» (Rus.Library).

Контракт модуля (см. settings.lua): возвращает дескриптор
{ name, title, init?, show }. Клиент и экраны — WBBooksClient.lua /
WBBooksMenu.lua (шлюз /api/wb-api, источник — комплект исследования
«Book services API» 2026-12-20, см. BOOK_SERVICES_API.md).
]]
local Bookshelf = require("bookshelf")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/wb_books.lua")
end

local M = {
    name = "wb_books",
    title = "WB Книги",

    init = function()
        -- книги, скачанные до появления общей полки «Скачанные книги»
        -- (или без записи в ней), полка находит в папке скачивания модуля
        -- и регистрирует сама — при каждом своём открытии
        Bookshelf.set_provider("wb_books", {
            source = "WB Книги",
            discover = function()
                return Bookshelf.scan_folder(require("WBBooksMenu").download_folder(settings()))
            end,
        })
    end,

    show = function()
        return require("WBBooksMenu").show{}
    end,
}

return M
