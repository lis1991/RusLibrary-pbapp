--[[
OPDSMenu.lua — модуль «OPDS-каталоги» Rus.Library: список каталогов,
навигация по фидам, поиск, карточка книги, скачивание.

Интерфейс построен по образцу модуля Author.Today / ЛитРес (koshim.Menu,
InputDialog, ConfirmBox, InfoMessage; тулбар «← Выход» рисует фреймворк).

Несколько каталогов: настройки модуля (settings/opds.lua) хранят СПИСОК
каталогов {name, url, user, password}; корневое меню модуля — строки
каталогов, «Готовые каталоги…» (пресеты из OPDSPresets.lua), «Добавить
каталог…» и «Настройки каталогов…» (изменить/удалить).
Каждый каталог может требовать свой логин/пароль (HTTP Basic, опционально).

Навигация: вложенные разделы — новые экраны со стеком «← Назад»;
постраничные фиды — «Ещё…» по rel=next; поиск — по OpenSearch-шаблону
каталога (см. OPDSClient). Скачанные книги кладутся в папку
{download_folder}/opds/<каталог>/, открываются стандартной читалкой и
регистрируются в ОБЩЕЙ полке «Скачанные книги» (bookshelf фреймворка,
модуль shelf): пометка источника — название каталога.
]]
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InputDialog = require("koshim.inputdialog")
local InfoMessage = require("koshim.infomessage")
local ConfirmBox = require("koshim.confirmbox")
local ReaderUI = require("koshim.readerui")
local NetworkMgr = require("koshim.networkmgr")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer

local OPDSClient = require("OPDSClient")
local Presets = require("OPDSPresets")
local Bookshelf = require("bookshelf")

local M = { VERSION = "2.0.0" }

-- ------------------------------------------------------------------
-- Настройки и клиент
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/opds.lua")
end

local function default_download_folder()
    return DataStorage.getDataDir() .. "/opds"
end

-- Каталог скачивания (настройка или умолчание) — для авторегистрации уже
-- скачанных файлов на общей полке (Bookshelf.discover_all)
function M.download_folder(s)
    return s:readSetting("download_folder") or default_download_folder()
end

-- Список каталогов: { {name=, url=, user=, password=}, ... }
local function get_catalogs(s)
    local list = s:readSetting("catalogs")
    if type(list) ~= "table" then list = {} end
    return list
end

local function save_catalogs(s, catalogs)
    s:saveSetting("catalogs", catalogs)
    s:flush()
end

-- Клиент конкретного каталога (логин/пароль — на клиента)
local function open_client(catalog)
    return OPDSClient:new{
        user = catalog and catalog.user or nil,
        password = catalog and catalog.password or nil,
    }
end

-- Каталог по имени (для обновления скачанной книги с его creds)
local function catalog_by_name(s, name)
    for _, catalog in ipairs(get_catalogs(s)) do
        if tostring(catalog.name or "") == tostring(name or "") then
            return catalog
        end
    end
    return nil
end

-- Обновление скачанной книги: перекачать тот же acquisition-файл.
-- Экспортируется для провайдера общей полки (main.lua модуля).
function M.update_book(s, book)
    local catalog = catalog_by_name(s, book.source)
    if not catalog then
        return nil, "каталог «" .. tostring(book.source)
            .. "» удалён из настроек — обновление недоступно"
    end
    local resp = open_client(catalog):fetch(book.url)
    if not resp.ok then
        return nil, resp.error or ("HTTP " .. tostring(resp.status))
    end
    if not resp.body or #resp.body == 0 then
        return nil, "сервер вернул пустой файл"
    end
    local fh = io.open(book.path, "wb")
    if not fh then
        return nil, "не удалось записать файл:\n" .. tostring(book.path)
    end
    fh:write(resp.body)
    fh:close()
    book.size = #resp.body
    return true, "Обновлено: " .. tostring(book.title or book.path)
end

local function show_info(text, timeout)
    UIM:show(InfoMessage:new{ text = text, timeout = timeout })
end

-- Транзитные InfoMessage под полноэкранным меню не живут (тот же приём,
-- что у ЛитРес/Яндекс Книг): вычищаем перед показом каждого меню.
local function pop_transients()
    while UIM:top() and UIM._stack[#UIM._stack]._transient do
        UIM:close(UIM:top())
    end
end

-- mkdir по сегментам (как в YandexBooksMenu): lfs-шим — mkdir(2) без рекурсии
local function ensure_dir(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.mkdir then
        local acc = ""
        for seg in path:gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
end

-- Все сетевые потоки идут через framework (как у остальных модулей)
local function online_flow(fn)
    NetworkMgr.runWhenConnected(fn)
end

-- ------------------------------------------------------------------
-- Списки: каркас как у ЛитРес (тулбар рисует koshim.Menu)
-- ------------------------------------------------------------------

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
        card_page_pool = opts.card_page_pool,
        card_page_fetch = opts.card_page_fetch,
    }
    list.close_callback = function()
        UIM:close(container)
    end
    pop_transients()
    container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    table.insert(container, list)
    UIM:show(container)
    return container
end

-- Безопасное имя папки/файла из названия каталога/книги
local function safe_name(text)
    return tostring(text or "opds"):gsub('[%c/\\:*?"<>|]', "_")
end

-- ------------------------------------------------------------------
-- Добавление/редактирование каталога (цепочка InputDialog)
-- ------------------------------------------------------------------

-- ask_fields(fields, done) — по InputDialog на поле; done(значения)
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

local function catalog_fields(existing)
    return {
        { key = "name", title = "Название каталога",
          description = "Как пункт в меню, например «Флибуста»",
          value = existing and existing.name or "", hint = "название" },
        { key = "url", title = "Адрес OPDS",
          description = "Ссылка на корневой фид, например "
              .. "https://example.org/opds/",
          value = existing and existing.url or "", hint = "https://…" },
        { key = "user", title = "Логин (необязательно)",
          description = "Только если каталог требует входа; иначе пусто",
          value = existing and existing.user or "", hint = "логин" },
        { key = "password", title = "Пароль (необязательно)",
          value = existing and existing.password or "", hint = "пароль",
          password = true },
    }
end

local function add_catalog_flow(s)
    ask_fields("Добавить каталог", catalog_fields(nil), function(values)
        if values.name == "" or values.url == "" then
            show_info("Название и адрес каталога обязательны.", 10)
            return
        end
        values.url = OPDSClient.normalize_url(values.url)
        local catalogs = get_catalogs(s)
        catalogs[#catalogs + 1] = values
        save_catalogs(s, catalogs)
        show_info("Каталог «" .. values.name .. "» добавлен.", 6)
        M.show(s) -- перерисовать корень с новым каталогом
    end)
end

-- Готовые каталоги (OPDSPresets.lua): открытые OPDS с проверенными
-- адресами. Пресет копируется в пользовательский список и дальше живёт
-- как обычный каталог (можно менять и удалять). Свой сервер — через
-- «Добавить каталог…», логинов у пресетов нет.
local function choose_preset(s)
    local container
    local items = {}
    for _, preset in ipairs(Presets.list) do
        items[#items + 1] = {
            text = preset.name,
            subtitle = preset.note or preset.url,
            callback = function()
                local catalogs, added = Presets.add(get_catalogs(s), preset)
                if not added then
                    show_info("«" .. tostring(preset.name)
                        .. "» уже в списке каталогов.", 8)
                    return
                end
                save_catalogs(s, catalogs)
                if container then UIM:close(container) end
                show_info("Каталог «" .. tostring(preset.name)
                    .. "» добавлен.", 6)
                M.show(s) -- перерисовать корень с новым каталогом
            end,
        }
    end
    items[#items + 1] = { text_block =
        "Готовые — открытые OPDS-каталоги с проверенными адресами. "
        .. "Свой сервер (Calibre, calibre-web и т.п.) добавляйте через "
        .. "«Добавить каталог…»." }
    container = show_items("Готовые каталоги", items, { back = true })
end

local function manage_catalogs(s)
    local catalogs = get_catalogs(s)
    local container
    local items = {}
    for index, catalog in ipairs(catalogs) do
        items[#items + 1] = {
            text = catalog.name or ("#" .. tostring(index)),
            subtitle = catalog.url,
            callback = function()
                local actions_container
                local actions = {
                    {
                        text = "Изменить…",
                        callback = function()
                            -- экраны, которые заменит перерисовка M.show
                            if actions_container then
                                UIM:close(actions_container)
                            end
                            if container then UIM:close(container) end
                            ask_fields("Изменить каталог",
                                catalog_fields(catalog), function(values)
                                    values.name = values.name ~= ""
                                        and values.name or catalog.name
                                    values.url = values.url ~= ""
                                        and OPDSClient.normalize_url(
                                            values.url)
                                        or catalog.url
                                    catalogs[index] = values
                                    save_catalogs(s, catalogs)
                                    show_info("Сохранено.", 6)
                                    M.show(s)
                                end)
                        end,
                    },
                    {
                        text = "Удалить",
                        callback = function()
                            UIM:show(ConfirmBox:new{
                                text = "Удалить каталог «"
                                    .. tostring(catalog.name) .. "» "
                                    .. "из списка? (Скачанные книги "
                                    .. "останутся.)",
                                ok_text = "Удалить",
                                cancel_text = "Отмена",
                                ok_callback = function()
                                    if actions_container then
                                        UIM:close(actions_container)
                                    end
                                    if container then
                                        UIM:close(container)
                                    end
                                    table.remove(catalogs, index)
                                    save_catalogs(s, catalogs)
                                    show_info("Каталог удалён.", 6)
                                    M.show(s)
                                end,
                            })
                        end,
                    },
                }
                actions_container = show_items(
                    "Каталог: " .. tostring(catalog.name), actions,
                    { back = true })
            end,
        }
    end
    if #items == 0 then
        items[#items + 1] = { text_block =
            "Список каталогов пуст.\nДобавьте каталог из корневого меню." }
    end
    container = show_items("Настройки каталогов", items, { back = true })
end

-- ------------------------------------------------------------------
-- Скачивание книги
-- ------------------------------------------------------------------

local function download_acquisition(s, client, catalog, entry, acq)
    show_info("Скачиваем " .. tostring(acq.label) .. "…")
    local resp = client:fetch(acq.href)
    if not resp.ok then
        show_info("Скачивание не удалось:\n" .. tostring(resp.error
            or ("HTTP " .. tostring(resp.status))), 12)
        return
    end
    if not resp.body or #resp.body == 0 then
        show_info("Сервер вернул пустой файл.", 12)
        return
    end
    local folder = M.download_folder(s)
        .. "/opds/" .. safe_name(catalog and catalog.name or "opds")
    ensure_dir(folder)
    local path = folder .. "/" .. safe_name(entry.title) .. "."
        .. tostring(acq.ext or "bin")
    local fh = io.open(path, "wb")
    if not fh then
        show_info("Не удалось записать файл:\n" .. path, 12)
        return
    end
    fh:write(resp.body)
    fh:close()
    -- ОБЩАЯ полка скачанного (bookshelf фреймворка): книга появится в
    -- «Скачанные книги» с пометкой источника (название каталога) и
    -- адресом для обновления; владелец записи — этот модуль (kind)
    Bookshelf.record{
        path = path,
        title = entry.title,
        author = entry.author,
        ext = tostring(acq.ext or "bin"),
        source = catalog and catalog.name or "OPDS",
        url = acq.href,
        kind = "opds",
        size = #resp.body,
        time = os.time(),
    }
    UIM:show(ConfirmBox:new{
        text = "Скачано: " .. path
            .. string.format("\n\nРазмер: %.1f МБ\n\nОткрыть сейчас?",
                #resp.body / 1048576),
        ok_text = "Открыть",
        cancel_text = "Позже",
        ok_callback = function()
            pcall(function() ReaderUI.showReader(ReaderUI, path) end)
        end,
    })
end

-- ------------------------------------------------------------------
-- Карточка книги
-- ------------------------------------------------------------------

local function book_screen(s, client, catalog, entry, back)
    local items = {}
    items[#items + 1] = { text_block = tostring(entry.title or "?")
        .. (entry.author and ("\n" .. entry.author) or "") }
    if entry.summary and entry.summary ~= "" then
        items[#items + 1] = { text_block = entry.summary }
    end
    local sorted = OPDSClient.sort_acquisitions(entry.acquisitions)
    for _, acq in ipairs(sorted) do
        items[#items + 1] = {
            text = "Скачать " .. tostring(acq.label) .. "…",
            callback = function()
                online_flow(function()
                    download_acquisition(s, client, catalog, entry, acq)
                end)
            end,
        }
    end
    if #sorted == 0 then
        items[#items + 1] = { text_block =
            "У этой записи нет файлов для скачивания." }
    end
    -- «← Назад» рисует тулбар (on_back перерисовывает фид без запроса)
    return show_items("О книге — " .. tostring(entry.title or "?"), items,
        { back = true, back_text = "← Назад", on_back = back })
end

-- ------------------------------------------------------------------
-- Навигация по фидам: стек экранов
-- ------------------------------------------------------------------

-- Экран одного фида: разделы (навигация), книги (публикации), «Ещё…»,
-- поиск. Кадр стека: { title, feed, stack } — стек хранится в самом
-- кадре, поэтому «← Назад» с любой глубины восстанавливает предыдущий
-- экран со своим стеком (без повторного запроса).
local function feed_screen(s, client, catalog, title, feed, stack)
    stack = stack or {}
    local function open()
        local items = {}

        -- поиск: прямой шаблон или OpenSearch Description уже разрулил load
        if feed.search_url then
            items[#items + 1] = {
                text = "Поиск в каталоге…",
                callback = function()
                    local dialog
                    dialog = InputDialog:new{
                        title = "Поиск: " .. tostring(feed.title or title),
                        input = "",
                        input_hint = "автор, название…",
                        buttons = { {
                            {
                                text = "Отмена",
                                callback = function() UIM:close(dialog) end,
                            },
                            {
                                text = "Найти",
                                callback = function()
                                    local value = (dialog:getInputText() or "")
                                        :gsub("^%s*(.-)%s*$", "%1")
                                    UIM:close(dialog)
                                    if value == "" then return end
                                    show_info("Ищем «" .. value .. "»…")
                                    local url = OPDSClient.build_search_url(
                                        feed.search_url, value)
                                    if not url then
                                        show_info("Каталог не дал шаблон "
                                            .. "поиска.", 10)
                                        return
                                    end
                                    local result, err = client:load(url)
                                    if not result then
                                        show_info("Ошибка поиска:\n"
                                            .. tostring(err), 12)
                                        return
                                    end
                                    if #(result.entries or {}) == 0 then
                                        show_info("Ничего не найдено.", 8)
                                        return
                                    end
                                    feed_screen(s, client, catalog,
                                        "Поиск: " .. value, result,
                                        { { title = title, feed = feed,
                                            stack = stack } })
                                end,
                            },
                        } },
                    }
                    UIM:show(dialog)
                    dialog:onShowKeyboard()
                end,
            }
        end
        if feed.up_url and #stack > 0 then
            items[#items + 1] = {
                text = "↑ " .. (feed.up_title or "Наверх"),
                callback = function()
                    local result, err = client:load(feed.up_url)
                    if not result then
                        show_info(tostring(err), 12)
                        return
                    end
                    feed_screen(s, client, catalog,
                        result.title or "Каталог", result, {})
                end,
            }
        end

        -- обложки публикаций: RAM-пул, как у ЛитРес/Яндекс Книг
        local cover_pool = {}
        local function cover_fetch(card)
            if not (card.cover_url and card.cover_id) then return nil end
            -- миниатюра прямо в фиде (Гутенберг отдаёт data:URI) —
            -- декодируем без сети
            if tostring(card.cover_url):sub(1, 5) == "data:" then
                local _, bytes = OPDSClient.decode_data_uri(card.cover_url)
                return bytes
            end
            local resp = client:fetch(card.cover_url)
            if resp.ok and resp.body and #resp.body > 0 then
                return resp.body
            end
            return nil
        end

        local entries = feed.entries or {}
        for _, entry in ipairs(entries) do
            if entry.publication then
                local row = {
                    text = entry.title or "?",
                    subtitle = entry.author,
                    card = {
                        cover_id = tostring(entry.image or entry.thumbnail),
                        cover_url = entry.thumbnail or entry.image,
                        author = entry.author,
                    },
                    callback = function()
                        book_screen(s, client, catalog, entry, function()
                            open()
                        end)
                    end,
                }
                items[#items + 1] = row
            else
                items[#items + 1] = {
                    text = "▸ " .. (entry.title or "?"),
                    callback = function()
                        show_info("Загружаем раздел…")
                        local result, err = client:load(entry.url)
                        if not result then
                            show_info("Раздел не открыт:\n" .. tostring(err), 12)
                            return
                        end
                        local inner = {}
                        for i, frame in ipairs(stack) do
                            inner[i] = frame
                        end
                        inner[#inner + 1] = { title = title, feed = feed,
                            stack = stack }
                        feed_screen(s, client, catalog,
                            entry.title or "Раздел", result, inner)
                    end,
                }
            end
        end

        if feed.next_url then
            items[#items + 1] = {
                text = "Ещё…",
                callback = function()
                    show_info("Загружаем следующую страницу…")
                    local result, err = client:load(feed.next_url)
                    if not result then
                        show_info(tostring(err), 12)
                        return
                    end
                    -- страница ЗАМЕНЯЕТ текущий экран (тот же уровень стека)
                    feed_screen(s, client, catalog, title .. " (дальше)",
                        result, stack)
                end,
            }
        end
        if #items == 0 then
            items[#items + 1] = { text_block = "Каталог пуст." }
        end

        show_items(tostring(title or feed.title or "Каталог"), items, {
            back = true,
            back_text = #stack > 0 and "← Назад" or "← Выход",
            on_back = #stack > 0 and function()
                local parent = stack[#stack]
                feed_screen(s, client, catalog, parent.title, parent.feed,
                    parent.stack or {})
            end or nil,
            card_page_pool = cover_pool,
            card_page_fetch = cover_fetch,
        })
    end
    open()
end

-- Открытие каталога: фетч корневого фида → первый экран навигации
local function browse_catalog(s, catalog)
    show_info("Открываем «" .. tostring(catalog.name) .. "»…")
    online_flow(function()
        local client = open_client(catalog)
        local feed, err = client:load(OPDSClient.normalize_url(catalog.url))
        if not feed then
            show_info("Каталог не открылся:\n" .. tostring(err), 14)
            return
        end
        feed_screen(s, client, catalog, feed.title or catalog.name, feed, {})
    end)
end

-- ------------------------------------------------------------------
-- Корневое меню модуля
-- ------------------------------------------------------------------

function M.show(s)
    s = s or settings()
    local catalogs = get_catalogs(s)
    local container
    local items = {}
    for _, catalog in ipairs(catalogs) do
        items[#items + 1] = {
            text = catalog.name or "?",
            subtitle = catalog.url,
            callback = function() browse_catalog(s, catalog) end,
        }
    end
    items[#items + 1] = {
        text = "Добавить каталог…",
        callback = function()
            if container then UIM:close(container) end
            add_catalog_flow(s) -- по готовности перерисует M.show
        end,
    }
    items[#items + 1] = {
        text = "Готовые каталоги…",
        callback = function()
            if container then UIM:close(container) end
            choose_preset(s)
        end,
    }
    items[#items + 1] = {
        text = "Настройки каталогов…",
        callback = function() manage_catalogs(s) end,
    }
    if #catalogs == 0 then
        items[#items + 1] = { text_block =
            "Каталогов пока нет.\n«Готовые каталоги…» — открытые каталоги "
            .. "одним тапом; «Добавить каталог…» — адрес корневого "
            .. "OPDS-фида (OPDS 1/Atom и OPDS 2/JSON); логин и пароль — "
            .. "только для закрытых каталогов." }
    end
    container = show_items("OPDS-каталоги", items, { back = true })
end

-- Экспорт для смок-теста (без экрана): часть меню, проверяемая на ПК
M._safe_name = safe_name
M._update_book = M.update_book

return M
