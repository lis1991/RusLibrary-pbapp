--[[
WebDavMenu.lua — модуль «WebDAV» Rus.Library: перенос скрипта
webdav_sync2.app v1.4 (синхронизация папки устройства с WebDAV) в
интерфейс koshim.

Основной режим — КАТАЛОГ: открыли сервер → листинг папок (PROPFIND
Depth:1) → выбрали файл → скачали (файл кладётся в папку устройства с
тем же относительным путём и получает запись в полке скачанного с
пометкой сервера).

Экраны: список серверов (профилей) — их МОЖЕТ БЫТЬ НЕСКОЛЬКО («Добавить
сервер…»); в первом профиле при первом запуске импортируется старый
конфиг /mnt/ext1/applications/webdav.conf (совместимость с
webdav_sync2.app); настройки профиля (адрес/путь/логин/пароль/папка/
режим удаления); «Синхронизировать всё» — тот же поток, что в скрипте:
  чтение WebDAV рекурсивно (PROPFIND) → скачивание изменившихся файлов
  (штамп версии вместо curl --time-cond, см. WebDavSync.lua) → удаление
  отсутствующих на сервере (off/dry_run/on) → сводка; скачанное
  регистрируется в ОБЩЕЙ полке «Скачанные книги» (bookshelf
  фреймворка, модуль shelf), удалённое — убирается из полки вместе со
  строками в базе книг PocketBook (bookshelf.forget_book_db).
Журнал — как в скрипте (append в webdav_sync.log, если он доступен),
плюс host.log приложения.
]]
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InputDialog = require("koshim.inputdialog")
local InfoMessage = require("koshim.infomessage")
local ConfirmBox = require("koshim.confirmbox")
local NetworkMgr = require("koshim.networkmgr")
local ReaderUI = require("koshim.readerui")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer
local host = require("host")

local WebDavClient = require("WebDavClient")
local WebDavSync = require("WebDavSync")
local Bookshelf = require("bookshelf")

local M = { VERSION = "2.0.0" }

-- Константы скрипта
local DEFAULT_DEVICE_PATH = "/mnt/ext1/webdav/"
local DEFAULT_CONF_PATH = "/mnt/ext1/applications/webdav.conf"
local DEFAULT_LOG_PATH = "/mnt/ext1/applications/webdav_sync.log"

-- ------------------------------------------------------------------
-- Настройки и журналы
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/webdav.lua")
end

-- Список профилей: { {name, host, path, user, password, device_path,
--                     delete_mode, sync_subfolders}, ... }
local function get_servers(s)
    local list = s:readSetting("servers")
    if type(list) ~= "table" then list = {} end
    return list
end

local function save_servers(s, servers)
    s:saveSetting("servers", servers)
    s:flush()
end

-- Клиент профиля (host/path/creds — все операции через него)
local function open_client_for(profile)
    return WebDavClient:new{
        host = profile.host,
        path = profile.path,
        user = profile.user,
        password = profile.password,
    }
end

-- Регистрация скачанного файла в ОБЩЕЙ полке (книга с пометкой
-- сервера-источника и адресом для обновления; владелец — этот модуль)
local function register_download(book)
    book.kind = "webdav"
    Bookshelf.record(book)
end

-- Обновление скачанной книги: сервер ищется по имени из полки; файл
-- не изменился (If-Modified-Since/штамп) — «актуальна», изменился —
-- перекачивается; штамп и state синхронизируются. Экспортируется для
-- провайдера общей полки (main.lua модуля).
function M.update_book(s, book)
    local profile
    for _, candidate in ipairs(get_servers(s)) do
        if tostring(candidate.name or "") == tostring(book.source or "") then
            profile = candidate
            break
        end
    end
    if not profile then
        return nil, "сервер «" .. tostring(book.source)
            .. "» удалён из настроек — обновление недоступно"
    end
    local lm = book.stamp and tostring(book.stamp):match("^(.-)|") or nil
    local dl = open_client_for(profile):download(book.url,
        { if_modified_since = (lm and lm ~= "") and lm or nil })
    if dl.unchanged then
        return true, "На сервере изменений нет — книга актуальна."
    end
    if not dl.ok then
        return nil, tostring(dl.error or "Ошибка скачивания")
    end
    if not dl.body or #dl.body == 0 then
        return nil, "файл скачан с нулевым размером"
    end
    local fh = io.open(book.path, "wb")
    if not fh then
        return nil, "не удалось записать файл:\n" .. tostring(book.path)
    end
    fh:write(dl.body)
    fh:close()
    book.stamp = (dl.last_modified or "") .. "|" .. tostring(#dl.body)
    book.size = #dl.body
    if book.rel then
        local state = s:readSetting(
            "state_" .. tostring(profile.name or "")) or {}
        state[book.rel] = book.stamp
        s:saveSetting("state_" .. tostring(profile.name or ""), state)
        s:flush()
    end
    return true, "Обновлено: " .. tostring(book.title or book.path)
end

-- Импорт webdav.conf (формат скрипта: KEY=значение). Тихий: файла нет
-- (ПК, другая прошивка) — ничего не делаем; пароль НЕ логируем.
local function import_conf_file(path)
    local fh = io.open(tostring(path or DEFAULT_CONF_PATH), "r")
    if not fh then return nil end
    local conf = {}
    for line in fh:lines() do
        local key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if key then conf[key] = value end
    end
    fh:close()
    if not conf.SERVER_HOST or conf.SERVER_HOST == "" then return nil end
    return {
        name = "Импорт из webdav.conf",
        host = conf.SERVER_HOST,
        path = conf.SERVER_PATH or "/dav/",
        user = conf.SERVER_USER or "",
        password = conf.SERVER_PASS or "",
        device_path = conf.DEVICE_PATH or DEFAULT_DEVICE_PATH,
        delete_mode = conf.DELETE_MODE or "dry_run",
        sync_subfolders = conf.SYNC_SUBFOLDERS ~= "false",
    }
end

-- Журнал: append в файл (если доступен) + host.log. Формат строк —
-- как у скрипта: "дд/мм/гггг чч:мм:сс текст"
local function make_logger(profile)
    local function write(message)
        local line = os.date("%d/%m/%Y %H:%M:%S") .. " " .. message
        host.log("webdav:", message)
        if profile.log_file ~= false then
            local fh = io.open(tostring(profile.log_path or DEFAULT_LOG_PATH),
                "a")
            if fh then
                fh:write(line .. "\n")
                fh:close()
            end
        end
    end
    return write
end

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

-- ------------------------------------------------------------------
-- Чтение сервера рекурсивно (get_webdav_files скрипта)
-- ------------------------------------------------------------------

-- Возврат: files (список ресурсов-файлов), nil | nil, причина
local function collect_server_files(client, profile, logger)
    local exts = WebDavSync.split_extensions(
        profile.extensions or WebDavSync.DEFAULT_EXTENSIONS)
    local files = {}
    local queue = { profile.path }

    while #queue > 0 do
        local path = table.remove(queue)
        -- адрес сервера в журнал не пишем (приватен): только путь
        logger("Чтение каталога "
            .. (WebDavSync.rel_of(path, profile.path) or path))
        local resp = client:propfind(path)
        if not resp.ok then
            return nil, resp.error or "Ошибка чтения каталога"
        end
        local path_files, path_folders = WebDavSync.split_resources(
            resp.items, exts)
        for _, item in ipairs(path_files) do
            files[#files + 1] = item
        end
        if profile.sync_subfolders ~= false then
            for _, folder in ipairs(path_folders) do
                queue[#queue + 1] = folder.href
            end
        end
    end
    return files
end

-- mkdir по сегментам (lfs-шим — mkdir(2) без рекурсии), как в OPDSMenu
local function ensure_dirs(dir)
    if not dir then return end
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.mkdir then
        local acc = ""
        for seg in dir:gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
end

-- ------------------------------------------------------------------
-- КАТАЛОГ: навигация по папкам сервера, скачивание выбранного файла
-- ------------------------------------------------------------------

-- Скачивание файла, выбранного в каталоге. Файл кладётся в папку
-- устройства с тем же ОТНОСИТЕЛЬНЫМ путём, получает штамп версии
-- (следующая полная синхронизация не перекачает его) и запись в полке
-- скачанного (источник — название сервера).
local function download_from_browse(s, servers, index, file, name)
    local profile = servers[index]
    local device_path = profile.device_path or DEFAULT_DEVICE_PATH
    UIM:show(ConfirmBox:new{
        text = "Скачать «" .. name .. "»\nв папку " .. device_path .. "?",
        ok_text = "Скачать",
        cancel_text = "Отмена",
        ok_callback = function()
            NetworkMgr.runWhenConnected(function()
                show_info("Скачиваем " .. name .. "…")
                local dl = open_client_for(profile):download(file.href)
                if not dl.ok then
                    show_info(tostring(dl.error or "Ошибка скачивания"), 14)
                    return
                end
                if not dl.body or #dl.body == 0 then
                    show_info("Файл скачан с нулевым размером.", 12)
                    return
                end
                local rel = WebDavSync.url_decode(
                    WebDavSync.rel_of(file.href, profile.path)) or name
                local local_path = device_path .. rel
                ensure_dirs(local_path:match("^(.*/)[^/]+$"))
                local fh = io.open(local_path, "wb")
                if not fh then
                    show_info("Не удалось записать файл:\n"
                        .. local_path, 12)
                    return
                end
                fh:write(dl.body)
                fh:close()
                local stamp = WebDavSync.stamp_of(file)
                local state = s:readSetting(
                    "state_" .. tostring(profile.name or "")) or {}
                state[rel] = stamp
                s:saveSetting("state_" .. tostring(profile.name or ""),
                    state)
                s:flush()
                register_download({
                    path = local_path,
                    title = rel:match("[^/]+$") or rel,
                    ext = rel:match("%.(%w+)$"),
                    source = profile.name,
                    url = file.href,
                    stamp = stamp,
                    rel = rel,
                    size = #dl.body,
                    time = os.time(),
                })
                UIM:show(ConfirmBox:new{
                    text = "Скачано: " .. local_path
                        .. string.format(
                            "\n\nРазмер: %.1f МБ\n\nОткрыть сейчас?",
                            #dl.body / 1048576),
                    ok_text = "Открыть",
                    cancel_text = "Позже",
                    ok_callback = function()
                        pcall(function()
                            ReaderUI.showReader(ReaderUI, local_path)
                        end)
                    end,
                })
            end)
        end,
    })
end

-- Экран одного каталога сервера: папки — провалиться, файлы — скачать.
-- Стек — как в OPDSMenu: кадр хранит свой стек, «← Назад» с любой
-- глубины восстанавливает предыдущий каталог без повторных запросов.
local function browse_server(s, servers, index, path, stack)
    local profile = servers[index]
    path = path or profile.path
    stack = stack or {}
    local container
    local function open()
        NetworkMgr.runWhenConnected(function()
            show_info("Читаем «"
                .. tostring(profile.name or "сервер") .. "»…")
            local resp = open_client_for(profile):propfind(path)
            if not resp.ok then
                show_info(tostring(resp.error or "Ошибка чтения каталога"),
                    14)
                return
            end
            local exts = WebDavSync.split_extensions(
                profile.extensions or WebDavSync.DEFAULT_EXTENSIONS)
            local files, folders = WebDavSync.split_resources(
                resp.items, exts)
            table.sort(folders, function(a, b) return a.href < b.href end)
            table.sort(files, function(a, b) return a.href < b.href end)

            local items = {}
            for _, folder in ipairs(folders) do
                local name = WebDavSync.url_decode(
                    WebDavSync.rel_of(folder.href, path) or folder.href)
                    :gsub("/$", "")
                items[#items + 1] = {
                    text = "▸ " .. name .. "/",
                    callback = function()
                        if container then UIM:close(container) end
                        local inner = {}
                        for i, frame in ipairs(stack) do
                            inner[i] = frame
                        end
                        inner[#inner + 1] = { path = path, stack = stack }
                        browse_server(s, servers, index, folder.href, inner)
                    end,
                }
            end
            for _, file in ipairs(files) do
                local name = WebDavSync.url_decode(
                    WebDavSync.rel_of(file.href, path) or file.href)
                items[#items + 1] = {
                    text = name,
                    subtitle = Bookshelf.fmt_size(file.size),
                    callback = function()
                        download_from_browse(s, servers, index, file, name)
                    end,
                }
            end
            if #items == 0 then
                items[#items + 1] = { text_block =
                    "Папка пуста или книг в ней нет." }
            end

            local display = WebDavSync.url_decode(
                WebDavSync.rel_of(path, profile.path) or "")
            local title_text = (display == nil or display == "")
                and "WebDAV: " .. tostring(profile.name or "?")
                or "Каталог: " .. display
            container = show_items(title_text, items, {
                back = true,
                back_text = #stack > 0 and "← Назад" or "← Выход",
                on_back = #stack > 0 and function()
                    local parent = stack[#stack]
                    browse_server(s, servers, index, parent.path,
                        parent.stack or {})
                end or nil,
            })
        end)
    end
    open()
end

-- ------------------------------------------------------------------
-- Сам поток полной синхронизации (основной поток скрипта)
-- ------------------------------------------------------------------

local function run_sync(s, profile)
    local logger = make_logger(profile)
    local client = open_client_for(profile)

    logger("Запуск синхронизации")
    show_info("Подключение…")

    local device_path = profile.device_path or DEFAULT_DEVICE_PATH
    if device_path == "" or device_path == "/" then
        show_info("Не задана локальная папка!", 12)
        return
    end

    -- 1) сервер: рекурсивный список файлов
    local server_files, err = collect_server_files(client, profile, logger)
    if not server_files then
        logger("Ошибка: " .. tostring(err))
        show_info(tostring(err), 14)
        return
    end

    -- 2) устройство: локальные файлы и mtime
    local local_files, local_dirs = WebDavSync.walk_local(device_path)
    local local_mt = {}
    for _, rel in ipairs(local_files or {}) do
        local_mt[rel] = WebDavSync.file_mtime(device_path .. rel)
    end

    -- 3) план: что качать, что удалить
    local state = s:readSetting("state_" .. tostring(profile.name or "")) or {}
    local plan = WebDavSync.plan{
        server_files = server_files,
        local_files = local_files or {},
        local_mt = local_mt,
        state = state,
        device_path = device_path,
        server_path = profile.path,
        extensions = profile.extensions,
    }

    local num_errors = 0
    -- полка ОБЩАЯ (bookshelf фреймворка): читаем её список, а не свой
    local downloads = Bookshelf.shared_list()
    if #plan.downloads == 0 then
        logger("Нет файлов для синхронизации")
        show_info("Нет файлов для синхронизации"
            .. (plan.unchanged > 0
                and (" (актуальны: " .. plan.unchanged .. ")") or ""), 10)
    else
        logger(string.format("Найдено файлов: %d. Синхронизация…",
            #plan.downloads))
    end

    -- 4) скачивание: по файлу за сообщением (InfoMessage заменяет
    -- предыдущее — экран живёт, как dialog ICON_INFO в скрипте)
    for index, item in ipairs(plan.downloads) do
        show_info(string.format("Файл %d/%d: %s", index, #plan.downloads,
            item.rel), 1)
        logger(string.format("  Файл №%d : %s", index, item.rel))
        local dl = client:download(item.href,
            { if_modified_since = item.if_modified_since })
        if dl.unchanged then
            -- legacy-файл не изменился: ставим штамп, качать не нужно
            state[item.rel] = item.stamp
        elseif not dl.ok then
            logger("  => Ошибка: " .. tostring(dl.error))
            num_errors = num_errors + 1
        elseif not dl.body or #dl.body == 0 then
            -- скрипт: «файл скачан с нулевым размером» — ошибка
            logger("  => Ошибка: файл скачан с нулевым размером")
            pcall(os.remove, item.local_path)
            num_errors = num_errors + 1
        else
            ensure_dirs(item.local_path:match("^(.*/)[^/]+$"))
            local fh = io.open(item.local_path, "wb")
            if fh then
                fh:write(dl.body)
                fh:close()
                state[item.rel] = item.stamp -- аналог --remote-time
                -- ОБЩАЯ полка скачанного: источник — имя сервера
                downloads = Bookshelf.register(downloads, {
                    path = item.local_path,
                    title = item.rel:match("[^/]+$") or item.rel,
                    ext = item.rel:match("%.(%w+)$"),
                    source = profile.name,
                    url = item.href,
                    stamp = item.stamp,
                    rel = item.rel,
                    kind = "webdav",
                    size = #dl.body,
                    time = os.time(),
                })
            else
                logger("  => Ошибка записи: " .. item.local_path)
                num_errors = num_errors + 1
            end
        end
    end
    s:saveSetting("state_" .. tostring(profile.name or ""), state)
    Bookshelf.shared_save(downloads)

    -- 5) удаление отсутствующих на сервере (DELETE_MODE скрипта)
    local delete_mode = profile.delete_mode or "dry_run"
    local num_deleted = 0
    if delete_mode ~= "off" then
        for _, rel in ipairs(plan.deletes) do
            if delete_mode == "dry_run" then
                logger("  -> [DRY_RUN] Файл " .. rel
                    .. " был бы удалён, т.к. он отсутствует на сервере")
            else
                logger("  -> Удаление файла " .. rel)
                local ok_rm = pcall(os.remove, device_path .. rel)
                if ok_rm then
                    num_deleted = num_deleted + 1
                    -- файл ушёл с сервера: запись из полки и строки в
                    -- базе книг PocketBook тоже убираем
                    downloads = Bookshelf.remove_by_path(downloads,
                        device_path .. rel)
                    pcall(Bookshelf.forget_book_db, device_path .. rel)
                end
            end
        end
        -- пустые папки (кроме корня) — только после файлов
        local empty_dirs = WebDavSync.find_empty_dirs(device_path) or {}
        for _, dir in ipairs(empty_dirs) do
            if delete_mode == "dry_run" then
                logger("  -> [DRY_RUN] Папка " .. dir .. " была бы удалена")
            else
                logger("  -> Удаление папки " .. dir)
                local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
                if ok_lfs and lfs and lfs.rmdir then
                    pcall(lfs.rmdir, dir)
                end
            end
        end
    end

    -- 6) сводка (тексты скрипта)
    local summary
    if num_errors ~= 0 then
        summary = string.format(
            "При синхронизации файлов (%d шт.) произошли ошибки (%d шт.)",
            #plan.downloads, num_errors)
    elseif #plan.downloads > 0 then
        summary = string.format(
            "Папка на устройстве %s синхронизирована.\nОбновлено файлов: "
            .. "%d шт.", device_path, #plan.downloads)
    else
        summary = "Нет файлов для синхронизации."
    end
    if num_deleted > 0 then
        Bookshelf.shared_save(downloads)
        summary = summary .. string.format("\nУдалено файлов: %d шт.",
            num_deleted)
    end
    logger(summary:gsub("\n", " "))
    logger("Завершение синхронизации")
    show_info(summary, 12)
end

-- ------------------------------------------------------------------
-- Настройки профиля
-- ------------------------------------------------------------------

local function ask_fields(title, fields, done)
    local values = {}
    local function ask(index)
        local spec = fields[index]
        if not spec then
            done(values)
            return
        end
        local dialog
        dialog = InputDialog:new{
            title = spec.title,
            description = spec.description,
            input = spec.value or "",
            input_hint = spec.hint,
            text_type = spec.password and "password" or nil,
            buttons = { {
                {
                    text = "Отмена",
                    callback = function() UIM:close(dialog) end,
                },
                {
                    text = index < #fields and "Дальше" or "Готово",
                    callback = function()
                        values[spec.key] = (dialog:getInputText() or "")
                            :gsub("^%s*(.-)%s*$", "%1")
                        UIM:close(dialog)
                        ask(index + 1)
                    end,
                },
            } },
        }
        UIM:show(dialog)
        dialog:onShowKeyboard()
    end
    ask(1)
end

-- Выбор одного значения из списка (режим удаления, подпапки).
-- Экран выбора закрывается перед done — вызывающий рисует свой.
local function choose_option(title, options, current, done)
    local container
    local items = {}
    for _, option in ipairs(options) do
        items[#items + 1] = {
            text = (option == current and "●  " or "     ") .. option.label,
            callback = function()
                if container then UIM:close(container) end
                done(option.value)
            end,
        }
    end
    container = show_items(title, items, { back = true })
end

local function profile_fields(existing)
    return {
        { key = "name", title = "Название сервера",
          value = existing and existing.name or "", hint = "например, Яндекс.Диск" },
        { key = "host", title = "Адрес сервера",
          description = "Без слэша на конце, как в webdav.conf",
          value = existing and existing.host or "", hint = "https://…" },
        { key = "path", title = "Папка на сервере",
          description = "Со слэшами с обоих концов",
          value = existing and existing.path or "/dav/",
          hint = "/dav/" },
        { key = "user", title = "Логин", value = existing and existing.user
            or "", hint = "логин" },
        { key = "password", title = "Пароль", value = existing
            and existing.password or "", hint = "пароль", password = true },
        { key = "device_path", title = "Папка на устройстве",
          description = "Создаётся автоматически",
          value = existing and existing.device_path or DEFAULT_DEVICE_PATH,
          hint = "/mnt/ext1/webdav/" },
    }
end

local function add_server_flow(s)
    ask_fields("Добавить сервер", profile_fields(nil), function(values)
        if values.name == "" or values.host == "" then
            show_info("Название и адрес сервера обязательны.", 10)
            return
        end
        values.delete_mode = "dry_run"
        values.sync_subfolders = true
        local servers = get_servers(s)
        servers[#servers + 1] = values
        save_servers(s, servers)
        show_info("Сервер «" .. values.name .. "» добавлен.", 6)
        M.show(s)
    end)
end

local function edit_server_flow(s, servers, index)
    local profile = servers[index]
    ask_fields("Изменить сервер", profile_fields(profile), function(values)
        values.name = values.name ~= "" and values.name or profile.name
        values.host = values.host ~= "" and values.host or profile.host
        values.path = values.path ~= "" and values.path or profile.path
        values.device_path = values.device_path ~= ""
            and values.device_path or profile.device_path
        values.delete_mode = profile.delete_mode
        values.sync_subfolders = profile.sync_subfolders
        servers[index] = values
        save_servers(s, servers)
        show_info("Сохранено.", 6)
        M.show(s)
    end)
end

-- ------------------------------------------------------------------
-- Меню сервера и корневое меню
-- ------------------------------------------------------------------

local function server_menu(s, servers, index)
    local profile = servers[index]
    local container
    local items = {
        {
            text = "Открыть каталог (выбор файлов)",
            callback = function()
                if container then UIM:close(container) end
                browse_server(s, servers, index)
            end,
        },
        {
            text = "Синхронизировать всё (как скрипт)",
            callback = function()
                NetworkMgr.runWhenConnected(function()
                    run_sync(s, profile)
                end)
            end,
        },
        {
            text = "Изменить настройки…",
            callback = function()
                if container then UIM:close(container) end
                edit_server_flow(s, servers, index) -- перерисует M.show
            end,
        },
        {
            text = "Режим удаления: " .. tostring(profile.delete_mode
                or "dry_run"),
            callback = function()
                choose_option("Режим удаления файлов, отсутствующих "
                    .. "на сервере", {
                    { value = "off", label = "off — не проверять" },
                    { value = "dry_run", label = "dry_run — только журнал" },
                    { value = "on", label = "on — удалять по-настоящему" },
                }, profile.delete_mode or "dry_run", function(value)
                    if container then UIM:close(container) end
                    profile.delete_mode = value
                    save_servers(s, servers)
                    show_info("Режим удаления: " .. value, 6)
                    M.show(s)
                end)
            end,
        },
        {
            text = "Подпапки: "
                .. (profile.sync_subfolders ~= false and "синхронизировать"
                    or "не синхронизировать"),
            callback = function()
                if container then UIM:close(container) end
                profile.sync_subfolders = profile.sync_subfolders == false
                save_servers(s, servers)
                server_menu(s, servers, index) -- перерисовать с новым значением
            end,
        },
        {
            text = "Удалить сервер из списка",
            callback = function()
                UIM:show(ConfirmBox:new{
                    text = "Удалить «" .. tostring(profile.name) .. "»? "
                        .. "(Файлы на устройстве и сервере останутся.)",
                    ok_text = "Удалить",
                    cancel_text = "Отмена",
                    ok_callback = function()
                        if container then UIM:close(container) end
                        table.remove(servers, index)
                        save_servers(s, servers)
                        show_info("Сервер удалён.", 6)
                        M.show(s)
                    end,
                })
            end,
        },
    }
    container = show_items("WebDAV: " .. tostring(profile.name or "?"),
        items, { back = true })
end

-- Первый запуск: тихий импорт webdav.conf (совместимость со скриптом)
local function ensure_imported(s)
    local servers = get_servers(s)
    if #servers > 0 then return servers end
    if s:readSetting("conf_imported") then return servers end
    local imported = import_conf_file(DEFAULT_CONF_PATH)
    s:saveSetting("conf_imported", true)
    if imported then
        servers[#servers + 1] = imported
        save_servers(s, servers)
    else
        s:flush()
    end
    return get_servers(s)
end

function M.show(s)
    s = s or settings()
    local servers = ensure_imported(s)
    local container
    local items = {}
    for index, profile in ipairs(servers) do
        -- Приватность: адрес сервера в меню не показывается — только
        -- название профиля (адрес виден в «Изменить настройки»).
        items[#items + 1] = {
            text = profile.name or ("#" .. tostring(index)),
            callback = function() server_menu(s, servers, index) end,
        }
    end
    items[#items + 1] = {
        text = "Добавить сервер…",
        callback = function()
            if container then UIM:close(container) end
            add_server_flow(s) -- по готовности перерисует M.show
        end,
    }
    if #servers == 0 then
        items[#items + 1] = { text_block =
            "Серверы не заданы.\n«Добавить сервер…» — адрес WebDAV-сервера. "
            .. "Старый webdav.conf подхватится автоматически при первом "
            .. "запуске." }
    end
    container = show_items("WebDAV", items, { back = true })
end

-- Экспорт для смок-теста (без экрана)
M._import_conf_file = import_conf_file
M._run_sync = run_sync
M._profile_fields = profile_fields
M._update_book = M.update_book

return M
