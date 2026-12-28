--[[main.lua — стартовый файл модуля «WebDAV синхронизация» (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua.

Перенос скрипта webdav_sync2.app v1.4: сеть — WebDavClient.lua
(PROPFIND/GET, Basic), алгоритм — WebDavSync.lua (чистая логика,
покрыта смок-тестом), интерфейс и поток синхронизации — WebDavMenu.lua
по образцу модулей Author.Today / ЛитРес. Серверов может быть несколько;
старый /mnt/ext1/applications/webdav.conf импортируется при первом
запуске в первый профиль.
]]

local WebDavMenu = require("WebDavMenu")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local M = {
    name = "webdav",
    title = "WebDAV синхронизация",

    init = function()
        -- ничего: конфиг импортируется лениво при первом открытии модуля
    end,

    show = function()
        WebDavMenu.show(LuaSettings:open(
            DataStorage.getSettingsDir() .. "/webdav.lua"))
    end,
}

return M
