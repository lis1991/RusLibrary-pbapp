--[[main.lua — стартовый файл модуля «WebDAV» (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua.

Перенос скрипта webdav_sync2.app v1.4: сеть — WebDavClient.lua
(PROPFIND/GET, Basic), алгоритм — WebDavSync.lua (чистая логика,
покрыта смок-тестом), интерфейс и поток синхронизации — WebDavMenu.lua
по образцу модулей Author.Today / ЛитРес. Основной режим — каталог
сервера с выбором файлов для скачивания; полная синхронизация — как в
скрипте. Серверов может быть несколько; старый
/mnt/ext1/applications/webdav.conf импортируется при первом запуске в
первый профиль.

Скачанное регистрируется в ОБЩЕЙ полке «Скачанные книги»
(lua/framework/bookshelf.lua, модуль shelf): при старте модуль
переносит туда свой старый личный список (migrate) и заявляет себя
владельцем своих книг (провайдер update — If-Modified-Since/штамп).
]]

local WebDavMenu = require("WebDavMenu")
local Bookshelf = require("bookshelf")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/webdav.lua")
end

local M = {
    name = "webdav",
    title = "WebDAV",

    init = function()
        -- старый личный список скачанного — в общую полку (один раз);
        -- конфиг webdav.conf импортируется лениво при первом открытии
        Bookshelf.migrate("webdav", settings())
        -- обновление книг этой полки с WebDAV-серверов — за модулем
        Bookshelf.set_provider("webdav", {
            source = "WebDAV",
            update = function(book)
                return WebDavMenu.update_book(settings(), book)
            end,
            -- книги, синхронизированные до появления общей полки (или без
            -- записи в ней): папка устройства каждого профиля, с теми же
            -- расширениями, что синхронизирует профиль
            discover = function()
                local WebDavSync = require("WebDavSync")
                local out = {}
                local servers = settings():readSetting("servers")
                for _, profile in ipairs(type(servers) == "table" and servers or {}) do
                    local exts = {}
                    for _, e in ipairs(WebDavSync.split_extensions(
                        profile.extensions or WebDavSync.DEFAULT_EXTENSIONS)) do
                        exts["." .. e] = true
                    end
                    for _, book in ipairs(Bookshelf.scan_folder(profile.device_path,
                        { recursive = true, exts = exts })) do
                        book.source = profile.name or "WebDAV"
                        out[#out + 1] = book
                    end
                end
                return out
            end,
        })
    end,

    show = function()
        WebDavMenu.show(settings())
    end,
}

return M
