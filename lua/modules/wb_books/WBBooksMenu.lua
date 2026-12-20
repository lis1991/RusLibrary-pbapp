--[[
WBBooksMenu.lua — модуль «WB Книги» Rus.Library: поиск, витрины каталога,
«Мои книги» (wb-api шлюз, см. WBBooksClient.lua и BOOK_SERVICES_API.md).

Особенности сервиса, отражённые в экранах:
  - каталог требует cookies-файл из браузера (антибот WBaaS); при 498
    клиент просит переэкспортировать куки — сообщение показывается;
  - обложки WB — только webp, прошивка PocketBook их не декодирует,
    поэтому списки рисуются ПРОСТОМ ВИДОМ (без обложки и плейсхолдера,
    от левого поля — тот же принцип, что в остальных модулях);
  - листинга книг по жанру в исследовании нет — жанровое дерево не
    подключено, навигация: поиск и страницы каталога (витрины);
  - скачивание не реализовано: ридер-контур WB исследованием не покрывался.
]]
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InputDialog = require("koshim.inputdialog")
local InfoMessage = require("koshim.infomessage")
local NetworkMgr = require("koshim.networkmgr")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer

local WBBooksClient = require("WBBooksClient")
local Vault = require("cookievault")
local CookieImport = require("cookieimport")

local ATUtils_ok, ATUtils = pcall(require, "ATUtils")

local M = { VERSION = "1.0.0" }

-- ------------------------------------------------------------------
-- Настройки и клиент
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/wb_books.lua")
end

local function default_cookies_path()
    return DataStorage.getDataDir() .. "/books_wildberries_cookies.txt"
end

-- старый plain-файл -> шифрованное хранилище (исходник удаляется)
local function migrate_cookies(s)
    pcall(Vault.migrate_file, "wb_books",
        s:readSetting("cookies_path") or default_cookies_path())
end

local function open_client(s)
    -- куки — из шифрованного хранилища; нет — старый путь по файлу
    local ok_text, text = pcall(Vault.export_text, "wb_books")
    if ok_text and text then
        return WBBooksClient:new{
            cookies_text = text,
            user_agent = s:readSetting("user_agent"),
            json = ATUtils_ok and ATUtils.json or nil,
        }
    end
    return WBBooksClient:new{
        cookies_file = s:readSetting("cookies_path") or default_cookies_path(),
        user_agent = s:readSetting("user_agent"),
        json = ATUtils_ok and ATUtils.json or nil,
    }
end

local function show_info(text, timeout)
    UIM:show(InfoMessage:new{ text = text, timeout = timeout })
end

local function pop_transients()
    while UIM:top() and UIM._stack[#UIM._stack]._transient do
        UIM:close(UIM:top())
    end
end

local function online_flow(s, fn)
    NetworkMgr.runWhenConnected(function()
        local client = open_client(s)
        fn(client)
    end)
end

-- ------------------------------------------------------------------
-- Списки (простой вид: обложек webp прошивка не рисует)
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
            text = "← Выход",
            callback = function()
                if container then UIM:close(container) end
            end,
        } or nil,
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

-- Строка книги → поля простого вида (автор/бейджи, без обложки).
local function book_row(book)
    local authors = {}
    for _, a in ipairs(type(book.authors) == "table" and book.authors or {}) do
        if type(a) == "table" and a.name then
            authors[#authors + 1] = a.name
        end
    end
    local info = {}
    if book.acquisition_model == "free" then
        info[#info + 1] = "бесплатно"
    elseif book.acquisition_model == "sub" then
        info[#info + 1] = "по подписке"
    elseif book.acquisition_model == "ppd" then
        info[#info + 1] = "продажа"
    end
    if book.type and book.type ~= "book" then
        info[#info + 1] = tostring(book.type)
    end
    return {
        text = book.name or "?",
        subtitle = #authors > 0 and table.concat(authors, ", ") or nil,
        info = #info > 0 and table.concat(info, " · ") or nil,
    }
end

local function show_books(title, books, on_pick, extras)
    local items = {}
    for _, book in ipairs(books or {}) do
        local row = book_row(book)
        local item = {
            text = row.text,
            card = { author = row.subtitle, badges = row.info },
            callback = function() on_pick(book) end,
        }
        items[#items + 1] = item
    end
    for _, extra in ipairs(extras or {}) do
        items[#items + 1] = extra
    end
    return show_items(title, items, { back = true })
end

-- «Ещё…» для offset-листингов.
local function more_extras(title, fetch_page, next_offset, limit, on_pick)
    if not next_offset then return {} end
    return { {
        text = "Ещё…",
        callback = function()
            show_info("Загружаем ещё…")
            local resp = fetch_page(next_offset, limit)
            if not resp.ok or #(resp.books or {}) == 0 then
                show_info("Дальше ничего нет.", 8)
                return
            end
            show_books(title .. " (дальше)", resp.books, on_pick,
                more_extras(title, fetch_page, next_offset + limit,
                    limit, on_pick))
        end,
    } }
end

-- ------------------------------------------------------------------
-- Карточка книги
-- ------------------------------------------------------------------

local function book_card(s, client, book)
    local row = book_row(book)
    local items = {}
    items[#items + 1] = { text_block = tostring(row.text)
        .. (row.subtitle and ("\n" .. row.subtitle) or "") }
    local function add(text)
        if text and text ~= "" then
            items[#items + 1] = { text_block = text }
        end
    end
    add(row.info and ("Доступ: " .. row.info) or nil)
    if type(book.blur) == "string" and book.blur ~= "" then
        add("Описание")
        items[#items + 1] = { text_block = book.blur }
    end

    -- подробности — из короткой карточки (перевод, страницы, время чтения)
    items[#items + 1] = {
        text = "Подробнее (короткая карточка)…",
        callback = function()
            show_info("Загружаем…")
            local resp = client:books_short(book.id, 1, 5, 0)
            if not resp.ok or #(resp.data or {}) == 0 then
                show_info("Карточка не получена:\n"
                    .. tostring(resp.error or "пусто"), 12)
                return
            end
            local short = resp.data[1]
            local extra = short and short.meta or {}
            local details = {}
            if extra.translator then
                details[#details + 1] = "Перевод: " .. tostring(extra.translator)
            end
            if tonumber(extra.pages_count) then
                details[#details + 1] = "Страниц: " .. extra.pages_count
            end
            if tonumber(extra.reading_time) then
                details[#details + 1] = "Время чтения: "
                    .. extra.reading_time .. " мин."
            end
            if type(short.sef_url) == "table"
                and type(short.sef_url.slug) == "string" then
                details[#details + 1] = "На сайте: books.wildberries.ru/"
                    .. short.sef_url.slug
            end
            local ditems = {}
            for _, d in ipairs(details) do
                ditems[#ditems + 1] = { text_block = d }
            end
            if #ditems == 0 then
                ditems[#ditems + 1] = { text_block = "Данных нет." }
            end
            show_items("Подробнее — " .. tostring(book.name or "?"),
                ditems, { back = true })
        end,
    }

    items[#items + 1] = {
        text_block = "Покупка и чтение — на сайте books.wildberries.ru: "
            .. "контур скачивания этим исследованием не покрывался."
    }
    items[#items + 1] = {
        text = "← Назад",
        callback = function() end,
    }
    return show_items("О книге — " .. tostring(book.name or "?"),
        items, { back = true })
end

-- ------------------------------------------------------------------
-- Потоки
-- ------------------------------------------------------------------

function M.search_flow(s, client)
    local dialog
    dialog = InputDialog:new{
        title = "Поиск в WB Книгах",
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
                    local resp = client:search(value, 20, 0)
                    if not resp.ok then
                        show_info("Ошибка поиска:\n" .. tostring(resp.error), 12)
                        return
                    end
                    local books = type(resp.data.books) == "table"
                        and resp.data.books or {}
                    if #books == 0 then
                        show_info("Ничего не найдено.", 8)
                        return
                    end
                    local pick = function(book) book_card(s, client, book) end
                    show_books("Поиск: " .. value, books, pick,
                        more_extras("Поиск: " .. value, function(offset, limit)
                            return client:search(value, limit, offset)
                        end, 20, 20, pick))
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

-- Витрина: страницы каталога (main/ebooks/audiobooks/children) →
-- секции → книги секции (limit/offset обязательны).
function M.showcase_flow(s, client)
    show_info("Загружаем страницы каталога…")
    local pages = client:pages()
    if not pages.ok or #(pages.data or {}) == 0 then
        show_info("Страницы каталога не получены:\n"
            .. tostring(pages.error or "пусто"), 12)
        return
    end
    local function open_page(page)
        show_info("Загружаем витрину «"
            .. tostring(page.page_name or page.page_id) .. "»…")
        local showcase = client:showcase(page.page_id)
        if not showcase.ok then
            show_info("Витрина не получена:\n" .. tostring(showcase.error), 12)
            return
        end
        local sections = type(showcase.data.sections) == "table"
            and showcase.data.sections or {}
        local sitems = {}
        for _, sec in ipairs(sections) do
            sitems[#sitems + 1] = {
                text = tostring(sec.name or sec.id or "?"),
                callback = function()
                    show_info("Загружаем секцию…")
                    local sec_resp = client:showcase_section(sec.id, 10, 0)
                    if not sec_resp.ok
                        or #(sec_resp.data.objects or {}) == 0 then
                        show_info("Секция пуста или недоступна:\n"
                            .. tostring(sec_resp.error or "книг нет"), 10)
                        return
                    end
                    local objects = sec_resp.data.objects or {}
                    local pick = function(book) book_card(s, client, book) end
                    show_books("Секция: " .. tostring(sec.name or "?"),
                        objects, pick,
                        more_extras("Секция: " .. tostring(sec.name or "?"),
                            function(offset, limit)
                                return client:showcase_section(sec.id,
                                    limit, offset)
                            end, 10, 10, pick))
                end,
            }
        end
        show_items("Витрина: " .. tostring(page.page_name or page.page_id),
            sitems, { back = true })
    end
    local items = {}
    for _, page in ipairs(pages.data) do
        items[#items + 1] = {
            text = tostring(page.page_name or page.page_id or "?"),
            callback = function() open_page(page) end,
        }
    end
    show_items("WB Книги — страницы каталога", items, { back = true })
end

-- «Мои книги» — нужны JWT-куки (wbid-sdk-access-token); ответ разбираем
-- аккуратно: у сервиса списки могут прийти в books/audiobooks/items.
function M.my_books_flow(s, client)
    show_info("Загружаем «Мои книги»…")
    local resp = client:my_books(0)
    if not resp.ok then
        show_info("«Мои книги» не получены:\n" .. tostring(resp.error), 12)
        return
    end
    local d = resp.data
    local lists = {}
    for _, key in ipairs({ "books", "audiobooks", "items", "data" }) do
        if type(d[key]) == "table" and #d[key] > 0 then
            lists[#lists + 1] = { key = key, items = d[key] }
        end
    end
    if #lists == 0 then
        show_info("Список пуст (или сервис отдал только счётчики: книг "
            .. tostring(d.total_books or "?") .. ", аудио "
            .. tostring(d.total_audiobooks or "?") .. ").", 12)
        return
    end
    local items = {}
    for _, list in ipairs(lists) do
        for _, book in ipairs(list.items) do
            if type(book) == "table" and (book.name or book.id) then
                local row = book_row(book)
                items[#items + 1] = {
                    text = row.text,
                    card = { author = row.subtitle, badges = row.info },
                    callback = function() book_card(s, client, book) end,
                }
            end
        end
    end
    show_items("Мои книги WB", items, { back = true })
end

-- Диагностика антибота одной строкой (как в исследовании).
function M.check_flow(s, client)
    show_info("Проверяем вход…")
    local st = client:check()
    if st.ok then
        show_info("Антибот пройден: домен отвечает, cookies живые"
            .. (st.real_site and " (WB Книги на месте)" or ""), 10)
    else
        show_info("Проверка не прошла:\n" .. tostring(st.error), 14)
    end
end

-- ------------------------------------------------------------------
-- Корневое меню модуля
-- ------------------------------------------------------------------

function M.show(o)
    o = o or {}
    local s = settings()
    local items = {}

    items[#items + 1] = {
        text = "Закрыть WB Книги",
        callback = function()
            if o.on_close then o.on_close() end
        end,
    }
    items[#items + 1] = {
        text = "Поиск книг…",
        callback = function()
            online_flow(s, function(client) M.search_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Каталог (витрины)…",
        callback = function()
            online_flow(s, function(client) M.showcase_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Мои книги…",
        callback = function()
            online_flow(s, function(client) M.my_books_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Проверить вход (антибот)…",
        callback = function()
            online_flow(s, function(client) M.check_flow(s, client) end)
        end,
    }
    -- ЕДИНОЕ окно импорта cookies: файл → шифрованное хранилище → удалить
    items[#items + 1] = {
        text = "Импорт cookies…",
        callback = function()
            CookieImport.show{ service = "wb_books" }
        end,
    }

    migrate_cookies(s) -- старый cookies.txt -> хранилище (если есть)
    show_items("WB Книги", items, { back = false })
end

return M
