--[[main.lua — стартовый файл модуля «OPDS-каталоги» (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua.

Логика перенесена из двух открытых OPDS-клиентов (см. OPDSClient.lua —
разбор фидов и поиск, PokOPDS + Pocketbook-OPDSClient). Интерфейс — как
у модулей Author.Today / ЛитРес (OPDSMenu.lua, koshim-фреймворк).
Каталогов может быть несколько: список хранится в settings/opds.lua.
]]

local OPDSMenu = require("OPDSMenu")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local M = {
    name = "opds",
    title = "OPDS-каталоги",

    init = function()
        -- настроек при старте не требует: каталоги добавляются в меню
    end,

    show = function()
        OPDSMenu.show(LuaSettings:open(
            DataStorage.getSettingsDir() .. "/opds.lua"))
    end,
}

return M
