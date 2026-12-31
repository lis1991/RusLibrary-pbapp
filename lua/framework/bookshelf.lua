--[[bookshelf.lua — ОБЩАЯ полка скачанных книг Rus.Library (фреймворк).

Едина для ВСЕХ книжных модулей (Author.Today, ЛитРес, Яндекс Книги,
WB Книги, OPDS, WebDAV и новые): каждый модуль после скачивания
регистрирует книгу здесь, а не в собственном списке. Читатель видит
одну полку — пункт «Скачанные книги» корневого меню (модуль shelf);
откуда книга — написано прямо у книги (подзаголовок строки,
«Источник: <каталог/сервер/сервис>»), сортировка «по источнику»
группирует список по сервисам.

Хранение — ОДИН файл на все модули: settings/downloads.lua, ключ
"downloads" — список записей:
  { path   = "/mnt/ext1/.../книга.epub",  -- уникальный ключ записи
    title  = "…", author = "…" | nil,
    ext    = "epub",
    source = "Флибуста" | "Author.Today",   -- «откуда книга» — у каждой
    kind   = "opds" | "webdav" | …,         -- модуль-владелец
    url    = "…" | nil,                     -- если сервис даёт обновление
    stamp  = "…" | nil,                     -- версия файла (WebDAV)
    time   = 1766900000 }                   -- момент скачивания

Модуль-владелец (kind) при старте регистрирует провайдера
(M.set_provider): update — перекачка книги с сервера (если сервис
даёт обновление), delete — уборка собственного состояния перед
удалением файла (например, кеш глав Author.Today). Сама полка умеет
без провайдера: файл, запись и строки системной базы PocketBook
(pb_progress.forgetBook) — та же чистка, что у Author.Today.

Старые личные списки модулей (ключ "downloads" в их настройках)
переносит M.migrate при старте приложения — один раз, идемпотентно.
]]
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InfoMessage = require("koshim.infomessage")
local ConfirmBox = require("koshim.confirmbox")
local ReaderUI = require("koshim.readerui")
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

local M = { VERSION = "2.0.0" }

-- Ключи сортировки: подпись + направление по умолчанию
M.SORT_KEYS = {
    { key = "time",   label = "по дате скачивания",  dir = "desc" },
    { key = "title",  label = "по названию",         dir = "asc" },
    { key = "author", label = "по автору",           dir = "asc" },
    { key = "source", label = "по источнику",        dir = "asc" },
}

-- ------------------------------------------------------------------
-- Чистая логика (покрывается смок-тестом на ПК)
-- ------------------------------------------------------------------

-- Регистрация книги: запись с тем же path заменяется (перекачали файл —
-- запись обновилась), новая добавляется. Возвращает новый список.
function M.register(list, book)
    if type(book) ~= "table" or type(book.path) ~= "string"
        or book.path == "" then
        return list or {}
    end
    local out = {}
    for _, item in ipairs(list or {}) do
        if item.path ~= book.path then out[#out + 1] = item end
    end
    out[#out + 1] = book
    return out
end

-- Удаление записи по пути. Возвращает новый список и удалённую запись.
function M.remove_by_path(list, path)
    local out, removed = {}, nil
    for _, item in ipairs(list or {}) do
        if item.path == path then removed = item
        else out[#out + 1] = item end
    end
    return out, removed
end

-- Запись по пути | nil.
function M.find_by_path(list, path)
    for _, item in ipairs(list or {}) do
        if item.path == path then return item end
    end
    return nil
end

local function lower_first(s)
    return tostring(s or ""):lower()
end

-- Сортировка. dir: "asc" | "desc" для любого ключа; записи с пустым
-- полем (автор не указан) — всегда в конец списка.
function M.sort_items(list, key, dir)
    local out = {}
    for _, item in ipairs(list or {}) do out[#out + 1] = item end
    local desc = dir == "desc"
    table.sort(out, function(a, b)
        if key == "time" then
            if desc then
                return (a.time or 0) > (b.time or 0)
            end
            return (a.time or 0) < (b.time or 0)
        end
        local field = key == "author" and "author"
            or key == "source" and "source" or "title"
        local va, vb = a[field], b[field]
        local empty_a = va == nil or va == ""
        local empty_b = vb == nil or vb == ""
        if empty_a ~= empty_b then return empty_b end
        if desc then
            return lower_first(va) > lower_first(vb)
        end
        return lower_first(va) < lower_first(vb)
    end)
    return out
end

-- Выбор сортировки: повторный выбор того же ключа меняет направление.
-- Возвращает key, dir (dir учитывается для time тоже).
function M.pick_sort(current_key, current_dir, picked_key)
    local default_dir = "asc"
    for _, spec in ipairs(M.SORT_KEYS) do
        if spec.key == picked_key then default_dir = spec.dir end
    end
    if picked_key == current_key then
        return picked_key, (current_dir == "desc") and "asc" or "desc"
    end
    return picked_key, default_dir
end

function M.sort_label(key, dir)
    for _, spec in ipairs(M.SORT_KEYS) do
        if spec.key == key then
            return spec.label .. (dir == "desc" and " ▼" or " ▲")
        end
    end
    return "по дате скачивания ▼"
end

-- ------------------------------------------------------------------
-- Общее хранилище и провайдеры модулей-владельцев
-- ------------------------------------------------------------------

-- Один файл настроек на все модули (см. шапку).
function M.shared()
    return LuaSettings:open(
        DataStorage.getSettingsDir() .. "/downloads.lua")
end

function M.shared_list()
    local list = M.shared():readSetting("downloads")
    return type(list) == "table" and list or {}
end

function M.shared_save(list)
    local s = M.shared()
    s:saveSetting("downloads", list)
    s:flush()
end

-- Регистрация книги в общей полке (path — ключ; перекачали файл —
-- запись обновилась). time проставляется автоматически. Возвращает
-- true, если запись принята.
function M.record(book)
    if type(book) ~= "table" or type(book.path) ~= "string"
        or book.path == "" then
        return false
    end
    if book.time == nil then book.time = os.time() end
    M.shared_save(M.register(M.shared_list(), book))
    return true
end

-- Убрать запись из общей полки (файл и базу PocketBook удаляет экран).
function M.shared_remove(path)
    M.shared_save(M.remove_by_path(M.shared_list(), path))
end

-- Число книг общей полки (для заголовка пункта меню).
function M.count()
    return #M.shared_list()
end

-- Перенос старого ЛИЧНОГО списка модуля в общую полку. Один раз:
-- после переноса ключ "downloads" у модуля снимается, повторный
-- вызов — no-op. Возвращает число перенесённых записей.
function M.migrate(kind, module_settings)
    if type(kind) ~= "string" or kind == ""
        or module_settings == nil then
        return 0
    end
    local legacy = module_settings:readSetting("downloads")
    if type(legacy) ~= "table" then return 0 end
    local moved = 0
    for _, book in ipairs(legacy) do
        if type(book) == "table" and type(book.path) == "string"
            and book.path ~= "" then
            book.kind = book.kind or kind
            M.record(book)
            moved = moved + 1
        end
    end
    module_settings:delSetting("downloads")
    module_settings:flush()
    return moved
end

-- Реестр провайдеров: модуль-владелец (kind) заявляет в main.lua при
-- старте, что умеет с СВОИМИ книгами в общей полке:
--   update = function(book) -> true[, сообщение] | nil, ошибка
--   delete = function(book)          -- убрать своё состояние (кеш,
--                                    -- манифесты…) ДО удаления файла
--   discover = function() -> { { path, title?, author?, url?, time? } }
--                                    -- книги, уже имеющиеся у модуля
--                                    -- (файлы на диске, манифесты) — полка
--                                    -- регистрирует их автоматически
--   source = "Название модуля"       -- пометка «откуда книга» для
--                                    -- обнаруженных книг
-- Нет провайдера — полка сама справляется (файл + база + запись).
local providers = {}

function M.set_provider(kind, provider)
    if type(kind) == "string" and kind ~= ""
        and type(provider) == "table" then
        providers[kind] = provider
    end
end

-- Провайдер записи | nil (kind не указан или модуль не заявлен).
function M.provider_for(book)
    if type(book) ~= "table" or type(book.kind) ~= "string" then
        return nil
    end
    local p = providers[book.kind]
    return type(p) == "table" and p or nil
end

-- Обновление возможно, когда у записи есть адрес и провайдер умеет.
function M.can_update(book)
    local provider = M.provider_for(book)
    return type(book.url) == "string" and book.url ~= ""
        and provider ~= nil and type(provider.update) == "function"
end

-- ------------------------------------------------------------------
-- Авторегистрация книг, уже имеющихся у модулей (жалоба 2026-12-31:
-- «общее окно скачанных книг должно автоматически регистрировать
-- имеющиеся файлы книг у модулей» — до этого книга попадала на полку
-- только в момент скачивания, и всё скачанное до появления полки
-- оставалось невидимым)
-- ------------------------------------------------------------------

-- Расширения файлов, которые полка считает книгами при обходе папок
-- модулей (ключи — с точкой, в нижнем регистре).
M.BOOK_EXTS = {
    [".fb2"] = true, [".epub"] = true, [".pdf"] = true, [".mobi"] = true,
    [".azw3"] = true, [".djvu"] = true, [".txt"] = true, [".rtf"] = true,
    [".doc"] = true, [".docx"] = true, [".html"] = true, [".htm"] = true,
    [".cbz"] = true, [".cbr"] = true, [".kepub"] = true,
}

-- Расширение имени файла («.epub», «.fb2.zip» — целиком) | nil
local function file_ext(name)
    local lower = tostring(name or ""):lower()
    if lower:match("%.fb2%.zip$") then return ".fb2.zip" end
    return lower:match("%.[a-z0-9]+$")
end

-- Слово начинается с прописной буквы: латиница A–Z или кириллица
-- U+0400–U+042F (UTF-8: D0 80–D0 AF; Ё и исторические буквы включены)
local function starts_uppercase(word)
    local b1, b2 = word:byte(1), word:byte(2)
    if not b1 then return false end
    if b1 >= 65 and b1 <= 90 then return true end
    return b1 == 0xD0 and b2 ~= nil and b2 >= 0x80 and b2 <= 0xAF
end

-- «Автор - Название» в имени файла → author, title; иначе title = имя.
-- Разбиваем только при уверенности: автор — 1–3 слова с прописной
-- («Иванов», «Лев Толстой»), название тоже с прописной. Иначе тире внутри
-- названия («Маги - это наш профиль!») не считается разделителем.
local function title_from_filename(base)
    local author, title = base:match("^(.-)%s*%-%s+(.+)$")
    if not author or author == "" or title == "" or not starts_uppercase(title) then
        return base, nil
    end
    local words, plausible = 0, true
    for word in author:gmatch("%S+") do
        words = words + 1
        if words > 3 or not starts_uppercase(word) then
            plausible = false
            break
        end
    end
    if not plausible then return base, nil end
    return title, author
end

local function file_mtime(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and type(lfs) == "table" then
        local mtime = lfs.attributes(path, "modification")
        if type(mtime) == "number" then return mtime end
    end
    return nil
end

--[[ Обход папки модуля: файлы-книги по расширению. opts:
   recursive — спускаться в подпапки (каталоги OPDS, циклы);
   exts      — свой набор расширений (таблица «.ext = true»), иначе BOOK_EXTS;
   source    — пометка «откуда книга»: строка или function(rel_dir).
   Возвращает список записей { path, title, author, ext, source, time } —
   time = время изменения файла (сортировка «по дате скачивания»). ]]
function M.scan_folder(root, opts)
    opts = opts or {}
    local out = {}
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or type(lfs) ~= "table" or type(lfs.dir) ~= "function"
        or type(root) ~= "string" or root == "" then
        return out
    end
    if lfs.attributes(root, "mode") ~= "directory" then return out end
    local exts = opts.exts or M.BOOK_EXTS
    local source_of = type(opts.source) == "function" and opts.source
        or function() return opts.source end
    local function walk(dir, rel)
        local iter, dir_obj = lfs.dir(dir)
        for name in iter, dir_obj do
            if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "." then
                local full = dir .. "/" .. name
                local mode = lfs.attributes(full, "mode")
                if mode == "directory" then
                    if opts.recursive then
                        walk(full, rel ~= "" and (rel .. "/" .. name) or name)
                    end
                elseif mode == "file" then
                    local ext = file_ext(name)
                    if ext and exts[ext] then
                        local title, author = title_from_filename(name:sub(1, #name - #ext))
                        out[#out + 1] = {
                            path = full,
                            title = title,
                            author = author,
                            ext = ext:sub(2),
                            source = source_of(rel),
                            time = file_mtime(full),
                        }
                    end
                end
            end
        end
    end
    walk(root, "")
    return out
end

--[[ Спросить модули об уже имеющихся книгах и добавить на полку те,
которых на ней нет. Существующие записи не меняются (в них могут быть
адрес обновления и штамп версии). Ошибка одного модуля не мешает
остальным. Возвращает число добавленных записей. ]]
function M.discover_all()
    local list = M.shared_list()
    local known = {}
    for _, item in ipairs(list) do known[item.path] = true end
    local added = 0
    for kind, provider in pairs(providers) do
        if type(provider.discover) == "function" then
            local ok, books = pcall(provider.discover)
            if not ok then
                -- модуль упал — остальные обрабатываются, полка открывается
                local ok_h, host = pcall(require, "host")
                if ok_h and type(host) == "table" and type(host.log) == "function" then
                    host.log("bookshelf: модуль «" .. tostring(kind) .. "» не перечислил свои книги:", tostring(books))
                end
            end
            if ok and type(books) == "table" then
                for _, book in ipairs(books) do
                    local mtime = type(book) == "table" and file_mtime(book.path) or nil
                    if mtime and type(book.path) == "string"
                        and book.path ~= "" and not known[book.path] then
                        -- файла нет на диске (хранилище не смонтировано,
                        -- удалён вне программы) — не регистрируем
                        known[book.path] = true
                        local ext = file_ext(book.path)
                        local title, author = book.title, book.author
                        if not title or title == "" then
                            title, author = title_from_filename(
                                book.path:match("([^/]+)$") or book.path)
                        end
                        list[#list + 1] = {
                            path = book.path,
                            title = title,
                            author = book.author or author,
                            ext = ext and ext:sub(2) or nil,
                            source = book.source or provider.source or kind,
                            kind = kind,
                            url = book.url,
                            time = book.time or mtime,
                        }
                        added = added + 1
                    end
                end
            end
        end
    end
    if added > 0 then M.shared_save(list) end
    return added
end

-- ------------------------------------------------------------------
-- Чистка системной базы PocketBook после удаления файла
-- ------------------------------------------------------------------

-- forgetBook чистит explorer-3.db (books_settings/bookshelfs_books/
-- booktogenre/social/books_fast_hashes/files/books_impl). Нет host.db
-- (ПК, другая прошивка) — чистить нечего, это не ошибка.
function M.forget_book_db(path)
    local ok, PB = pcall(require, "pb_progress")
    if not ok or not PB or not PB.available or not PB.available() then
        return true
    end
    PB.resetCache()
    local conn = PB._conn()
    if not conn then return true end
    return PB.forgetBook(conn, path)
end

-- ------------------------------------------------------------------
-- Экраны (koshim), как в модулях
-- ------------------------------------------------------------------

local function show_info(text, timeout)
    UIM:show(InfoMessage:new{ text = text, timeout = timeout })
end

local function pop_transients()
    while UIM:top() and UIM._stack[#UIM._stack]._transient do
        UIM:close(UIM:top())
    end
end

local function show_items(title, items, opts)
    opts = opts or {}
    local container
    local list = Menu:new{
        title = title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        back = opts.back ~= false and {
            text = opts.back_text or "← Выход",
            callback = function()
                if container then UIM:close(container) end
                if opts.on_back then opts.on_back() end
            end,
        } or nil,
    }
    list.close_callback = function() UIM:close(container) end
    pop_transients()
    container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    table.insert(container, list)
    UIM:show(container)
    return container
end

local function fmt_time(epoch)
    return epoch and os.date("%d.%m.%Y", epoch) or nil
end

-- Подзаголовок строки: автор и ОБЯЗАТЕЛЬНО источник («откуда книга»)
local function row_subtitle(book)
    local parts = {}
    if book.author and book.author ~= "" then
        parts[#parts + 1] = book.author
    end
    parts[#parts + 1] = "Источник: " .. tostring(book.source or "?")
    local downloaded = fmt_time(book.time)
    if downloaded then parts[#parts + 1] = downloaded end
    return table.concat(parts, " · ")
end

-- Короткий размер файла для карточки
local function fmt_size(size)
    if not size then return nil end
    if size >= 1048576 then
        return string.format("%.1f МБ", size / 1048576)
    end
    return string.format("%.0f КБ", size / 1024)
end
M.fmt_size = fmt_size

-- Экран полки (koshim). Общий для всех модулей: opts =
--   { title, back_text, on_back } — хранилище всегда одно (shared).
function M.show(opts)
    opts = opts or {}
    -- книги, уже имеющиеся у модулей, — на полку до отрисовки списка
    pcall(M.discover_all)
    local shared = M.shared()
    local container

    local function get_list()
        local list = shared:readSetting("downloads")
        return type(list) == "table" and list or {}
    end
    local function save_list(list)
        shared:saveSetting("downloads", list)
        shared:flush()
    end
    local function get_sort()
        local key = shared:readSetting("downloads_sort_key") or "time"
        local dir = shared:readSetting("downloads_sort_dir") or "desc"
        return key, dir
    end
    local function save_sort(key, dir)
        shared:saveSetting("downloads_sort_key", key)
        shared:saveSetting("downloads_sort_dir", dir)
        shared:flush()
    end

    -- Удаление: состояние модуля-владельца, файл, строки в базе
    -- PocketBook, запись полки
    local function confirm_remove(book)
        UIM:show(ConfirmBox:new{
            text = "Удалить «" .. tostring(book.title or book.path)
                .. "»?\nФайл и запись в базе книг PocketBook будут убраны.",
            ok_text = "Удалить",
            cancel_text = "Отмена",
            ok_callback = function()
                -- своё состояние модуля-владельца (кеш глав AT и т.п.)
                local provider = M.provider_for(book)
                local note
                if provider and type(provider.delete) == "function" then
                    local ok_del, err_del = pcall(provider.delete, book)
                    if not ok_del then
                        note = "\nДанные модуля убрать не удалось: "
                            .. tostring(err_del)
                    end
                end
                pcall(os.remove, book.path)
                local ok_db, err_db = M.forget_book_db(book.path)
                if not ok_db then
                    -- база занята сканером: строки уберёт следующий скан,
                    -- удаление книги не отменяем
                    show_info("Файл удалён; база книг занята — строки "
                        .. "уберутся сканером.", 10)
                end
                local list = M.remove_by_path(get_list(), book.path)
                save_list(list)
                show_info("Удалено: " .. tostring(book.title or book.path)
                    .. (note or ""), 6)
                M.show(opts) -- перерисовать полку
            end,
        })
    end

    -- Обновление: решение о загрузке — за модулем-владельцем (провайдер)
    local function update_book(book)
        local provider = M.provider_for(book)
        if not provider or type(provider.update) ~= "function" then
            return
        end
        show_info("Проверяем обновление…", 2)
        local ok, message = provider.update(book)
        if ok then
            book.time = os.time()
            M.record(book) -- запись уже в общей полке — обновим поля
            show_info(message or "Книга обновлена.", 8)
        else
            show_info("Обновление не удалось:\n" .. tostring(message), 12)
        end
        M.show(opts)
    end

    -- Карточка книги: открыть/обновить/удалить
    local function book_screen(book)
        local items = {
            { text_block = tostring(book.title or "?")
                .. (book.author and ("\n" .. book.author) or "") },
            { text_block = "Источник: " .. tostring(book.source or "?")
                .. (fmt_time(book.time)
                    and ("\nСкачано: " .. fmt_time(book.time)) or "") },
            { text_block = "Файл: " .. tostring(book.path)
                .. (fmt_size(book.size)
                    and ("\nРазмер: " .. fmt_size(book.size)) or "") },
        }
        items[#items + 1] = {
            text = "Открыть книгу",
            callback = function()
                pcall(function()
                    ReaderUI.showReader(ReaderUI, book.path)
                end)
            end,
        }
        if book.url and M.can_update(book) then
            items[#items + 1] = {
                text = "Обновить с сервера",
                callback = function() update_book(book) end,
            }
        end
        items[#items + 1] = {
            text = "Удалить книгу",
            callback = function() confirm_remove(book) end,
        }
        show_items(tostring(book.title or "Книга"), items, {
            back = true, back_text = "← Назад",
            on_back = function() M.show(opts) end,
        })
    end

    local function open()
        local key, dir = get_sort()
        local sorted = M.sort_items(get_list(), key, dir)
        local items = {}

        items[#items + 1] = {
            text = "Сортировка: " .. M.sort_label(key, dir),
            callback = function()
                local chooser
                local rows = {}
                for _, spec in ipairs(M.SORT_KEYS) do
                    rows[#rows + 1] = {
                        text = (spec.key == key and "●  " or "     ")
                            .. spec.label
                            .. (spec.key == key
                                and (dir == "desc" and " ▼" or " ▲") or ""),
                        callback = function()
                            if container then UIM:close(container) end
                            if chooser then UIM:close(chooser) end
                            local new_key, new_dir = M.pick_sort(
                                key, dir, spec.key)
                            save_sort(new_key, new_dir)
                            M.show(opts)
                        end,
                    }
                end
                chooser = show_items("Сортировка списка", rows,
                    { back = true, back_text = "← Назад" })
            end,
        }

        if #sorted == 0 then
            items[#items + 1] = { text_block =
                "Скачанных книг пока нет.\nСкачайте книгу в любом книжном "
                .. "модуле — она появится здесь с пометкой, откуда она." }
        end
        for _, book in ipairs(sorted) do
            items[#items + 1] = {
                text = tostring(book.title or book.path),
                subtitle = row_subtitle(book),
                callback = function() book_screen(book) end,
            }
        end

        container = show_items(tostring(opts.title
                or ("Скачанные книги (" .. #sorted .. ")")),
            items, { back = true,
              back_text = opts.back_text or "← Выход",
              on_back = opts.on_back })
    end

    open()
end

-- Экспорт для смок-теста (без экрана)
M._forget_book_db = M.forget_book_db

return M
