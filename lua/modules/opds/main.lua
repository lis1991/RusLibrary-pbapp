--[[main.lua — стартовый файл модуля «OPDS-каталоги» (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua.

Логика перенесена из двух открытых OPDS-клиентов (см. OPDSClient.lua —
разбор фидов и поиск, PokOPDS + Pocketbook-OPDSClient). Интерфейс — как
у модулей Author.Today / ЛитРес (OPDSMenu.lua, koshim-фреймворк).
Каталогов может быть несколько: список хранится в settings/opds.lua.

Скачанное регистрируется в ОБЩЕЙ полке «Скачанные книги»
(lua/framework/bookshelf.lua, модуль shelf): при старте модуль
переносит туда свой старый личный список (migrate) и заявляет себя
владельцем своих книг (провайдер update — перекачка acquisition-файла).
]]

local OPDSMenu = require("OPDSMenu")
local Bookshelf = require("bookshelf")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/opds.lua")
end

local M = {
    name = "opds",
    title = "OPDS-каталоги",

    init = function()
        -- старый личный список скачанного — в общую полку (один раз)
        Bookshelf.migrate("opds", settings())
        -- обновление книг этой полки с OPDS-серверов — за этим модулем
        Bookshelf.set_provider("opds", {
            source = "OPDS",
            update = function(book)
                return OPDSMenu.update_book(settings(), book)
            end,
            -- книги, скачанные до появления общей полки (или без записи в
            -- ней): файлы разложены по каталогам {download_folder}/opds/<каталог>/…
            discover = function()
                local root = OPDSMenu.download_folder(settings()) .. "/opds"
                return Bookshelf.scan_folder(root, { recursive = true,
                    source = function(rel) return rel:match("^([^/]+)") or "OPDS" end })
            end,
        })
    end,

    show = function()
        OPDSMenu.show(settings())
    end,
}

return M
