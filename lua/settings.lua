--[[
settings.lua — реестр модулей Rus.Library.

Единственное место, где перечислены модули приложения (аналог package.json
в node.js, но «наоборот»: не зависимости кода, а зарегистрированные
модули). Программа-загрузчик (app.lua) читает этот файл при старте:

  1) добавляет path каждого модуля и папку framework в package.path —
     внутри модуля обычные require("ИмяФайла") работают как раньше;
  2) в КАЖДОЙ папке модуля автоматически ищет стартовый файл main.lua
     и выполняет его — модуль возвращает таблицу-дескриптор:
       { name  = "...",  -- идентификатор, совпадает с записью ниже
         title = "...",  -- подпись пункта в корневом меню Rus.Library
         init  = function() end,  -- опционально: при старте приложения
         show  = function() end } -- открыть модуль из корневого меню
  3) строит корневое меню Rus.Library: строка на каждый модуль
     (порядок — как в modules ниже), последним — «Выход».

Как добавить модуль: положить папку с main.lua (дескриптором) и файлами
в modules/<имя>/ и дописать одну строку в modules — правка app.lua не
нужна.
]]

return {
    app = {
        name = "Rus.Library",   -- название приложения (корневое меню)
        version = "1.4.1",
    },

    -- «Фреймворк»: то, на чём работают модули, но что не является модулем —
    -- C-хост-обвязка на Lua (ui), мост системной базы PocketBook
    -- (pb_progress), UI-слой KOReader (koshim), заменители KOReader-модулей
    -- (shim). Папка добавляется в package.path первой.
    framework = {
        path = "framework",
    },

    modules = {
        { name = "author_today", title = "Author.Today",
          path = "modules/author_today" },
        { name = "yandex_books", title = "Яндекс Книги",
          path = "modules/yandex_books" },
        { name = "litres", title = "ЛитРес",
          path = "modules/litres" },
        { name = "wb_books", title = "WB Книги",
          path = "modules/wb_books" },
        { name = "opds", title = "OPDS-каталоги",
          path = "modules/opds" },
        { name = "webdav", title = "WebDAV",
          path = "modules/webdav" },
        { name = "shelf", title = "Скачанные книги",
          path = "modules/shelf" },
    },
}
