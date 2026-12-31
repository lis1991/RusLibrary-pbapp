--[[
main.lua — стартовый файл модуля «ЛитРес» (Rus.Library).

Контракт модуля (см. settings.lua): возвращает дескриптор
{ name, title, init?, show }. Клиент и экраны — LitresClient.lua /
LitresMenu.lua (foundation JSON API, источник — комплект исследования
«Book services API» 2026-12-20, см. BOOK_SERVICES_API.md).
]]
local Bookshelf = require("bookshelf")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/litres.lua")
end

local M = {
    name = "litres",
    title = "ЛитРес",

    init = function()
        -- книги, скачанные до появления общей полки «Скачанные книги»
        -- (или без записи в ней), полка находит в папке скачивания модуля
        -- и регистрирует сама — при каждом своём открытии
        Bookshelf.set_provider("litres", {
            source = "ЛитРес",
            discover = function()
                return Bookshelf.scan_folder(require("LitresMenu").download_folder(settings()))
            end,
        })
    end,

    show = function()
        return require("LitresMenu").show{}
    end,
}

return M
