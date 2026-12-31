--[[
WBBooksMenu.lua — модуль «WB Книги» Rus.Library: поиск, витрины каталога,
«Мои книги», скачивание книг в EPUB, прогресс чтения WB
(wb-api шлюз + site-API + ридер-контур, см. WBBooksClient.lua /
WBBooksContent.lua и BOOK_SERVICES_API.md).

Особенности сервиса, отражённые в экранах:
  - каталог требует cookies-файл из браузера (антибот WBaaS); при 498
    клиент просит переэкспортировать куки — сообщение показывается;
  - обложки WB — только webp, прошивка PocketBook их не декодирует,
    поэтому списки рисуются ПРОСТОМ ВИДОМ (без обложки и плейсхолдера,
    от левого поля — тот же принцип, что в остальных модулях);
  - листинга книг по жанру в исследовании нет — жанровое дерево не
    подключено, навигация: поиск и страницы каталога (витрины);
  - скачивание (HAR сессии чтения 2026-12-20): публикация собирается
    в EPUB из файлов контент-эндпоинта (WBBooksContent.download_book);
    путь публикации — из карточки (files.parsed, иначе из sample-пути);
    фрагмент (проба) скачивается отдельно. Листание сайта до конца
    дергает те же файлы глав по одному (лениво), финальный файл в spine
    называется end — отдельного «списка страниц» нет;
  - «Мои книги» и прогресс — site-API (как окно /my-books сайта,
    HAR v3 2026-12-20): список — GET /api/v2/catalog/book/my (карточки
    несут files.parsed — полная публикация качается без вывода из
    sample-пути); прогресс — GET/PUT /api/v1/acc/bookshelf/… (доля 0..1,
    1 = дочитана; cfi — файл главы + путь).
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

local WBBooksClient = require("WBBooksClient")
local WBBooksContent = require("WBBooksContent")
local Bookshelf = require("bookshelf")
local ybopf = require("yb_opf")
local Vault = require("cookievault")
local CookieImport = require("cookieimport")

local ATUtils_ok, ATUtils = pcall(require, "ATUtils")

local M = { VERSION = "1.2.0" }

-- ------------------------------------------------------------------
-- Настройки и клиент
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/wb_books.lua")
end

local function default_cookies_path()
    return DataStorage.getDataDir() .. "/books_wildberries_cookies.txt"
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
-- Скачивание (EPUB из ридер-контура)
-- ------------------------------------------------------------------

local function default_download_folder()
    return DataStorage.getDataDir() .. "/wb_books"
end

-- Каталог скачивания (настройка или умолчание) — для авторегистрации уже
-- скачанных файлов на общей полке (Bookshelf.discover_all)
function M.download_folder(s)
    return s:readSetting("download_folder") or default_download_folder()
end

local function ensure_dir(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.mkdir then
        -- mkdir(2) создаёт один уровень — идём по сегментам, как datastorage-шим
        local acc = ""
        for seg in path:gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
end

-- Путь публикации по id книги: короткая карточка → files.parsed /
-- вывод из sample-пути (WBBooksContent.content_path_from_card).
local function resolve_content_path(client, book_id)
    local resp = client:books_short(book_id, 1, 5, 0)
    if not resp.ok then
        return nil, "карточка не получена: " .. tostring(resp.error)
    end
    for _, short in ipairs(resp.data or {}) do
        if tostring(short.id or "") == tostring(book_id) then
            local path = WBBooksContent.content_path_from_card(short)
            if path then return path end
            break
        end
    end
    return nil, "в карточке нет пути публикации (files.parsed/sample) — "
        .. "книга, возможно, не в доступе аккаунта"
end

function M.download_book_online(s, client, content_path, author)
    local folder = M.download_folder(s)
    ensure_dir(folder)
    local bid = WBBooksContent.book_id_from_path(content_path) or "book"
    local tmp_path = folder .. "/.wb_" .. bid .. ".epub.part"

    show_info("WB Книги: запрашиваем книгу…")
    local ok, info = WBBooksContent.download_book(client, content_path, {
        out_path = tmp_path,
        -- транзитные InfoMessage сменяют друг друга на каждом шаге
        on_status = function(text)
            show_info("WB Книги: " .. text)
        end,
    })
    if not ok then
        os.remove(tmp_path)
        show_info("Ошибка скачивания:\n" .. tostring(info), 12)
        return
    end

    local final_path = folder .. "/"
        .. WBBooksContent.safe_filename(info.title) .. ".epub"
    os.remove(final_path)
    os.rename(tmp_path, final_path)
    s:saveSetting("last_book", final_path)
    s:saveSetting("last_title", info.title)
    s:flush()
    -- ОБЩАЯ полка скачанного (bookshelf фреймворка): пометка источника —
    -- «WB Книги». Обновления нет: у сервиса нет стабильного адреса
    -- собранного EPUB.
    Bookshelf.record{
        path = final_path,
        title = info.title,
        author = author,
        ext = "epub",
        source = "WB Книги",
        kind = "wb_books",
        size = info.size,
        time = os.time(),
    }

    local summary = string.format(
        "Книга скачана: %s\nГлав: %d. Иллюстраций: %d. Размер: %d КБ.%s\n\nОткрыть её сейчас?",
        info.title, info.chapters, info.images,
        math.ceil(info.size / 1024),
        #info.skipped > 0
            and ("\nПропущено файлов (иллюстрации): " .. #info.skipped) or "")
    UIM:show(ConfirmBox:new{
        text = summary,
        ok_text = "Да",
        cancel_text = "Нет",
        ok_callback = function()
            -- книга открывается системной читалкой (inkview OpenBook)
            local ok_open, err = pcall(ReaderUI.showReader, ReaderUI, final_path)
            if not ok_open then
                show_info("Не удалось открыть файл:\n" .. tostring(err)
                    .. "\n\nФайл: " .. final_path, 12)
            end
        end,
    })
end

-- Авторы карточки одной строкой (для записи в общей полке и book_row).
-- Объявлена ДО card_download: при объявлении ниже вызов из card_download
-- попадал на глобальную authors_line (nil) — скачивание из карточки падало.
local function authors_line(book)
    local authors = {}
    for _, a in ipairs(type(book.authors) == "table" and book.authors or {}) do
        if type(a) == "table" and a.name then
            authors[#authors + 1] = a.name
        end
    end
    return #authors > 0 and table.concat(authors, ", ") or nil
end

-- Скачивание из карточки: content_path из уже имеющегося объекта книги,
-- иначе добираем короткую карточку; фрагмент — по sample-пути.
local function card_download(s, client, book, want_sample)
    show_info("Ищем путь публикации…")
    local content_path = want_sample
        and WBBooksContent.sample_path_from_card(book)
        or WBBooksContent.content_path_from_card(book)
    if not content_path then
        local resp = client:books_short(tostring(book.id or ""), 1, 5, 0)
        for _, short in ipairs(resp.ok and resp.data or {}) do
            if tostring(short.id or "") == tostring(book.id or "") then
                content_path = want_sample
                    and WBBooksContent.sample_path_from_card(short)
                    or WBBooksContent.content_path_from_card(short)
                if content_path then break end
            end
        end
    end
    if not content_path then
        show_info(want_sample
            and "У книги нет фрагмента (sample) в карточке."
            or "Путь публикации не найден в карточке (files.parsed/sample) "
                .. "— книга, возможно, не в доступе аккаунта.", 12)
        return
    end
    M.download_book_online(s, client, content_path, authors_line(book))
end
M._card_download = card_download -- тест-хук: скачивание из карточки

-- «Скачать по ссылке…»: адрес страницы книги (/ebook/{id}/…, /book/{id})
-- или сам id → короткая карточка → путь публикации → скачивание.
function M.download_by_id_flow(s, client)
    local dialog
    dialog = InputDialog:new{
        title = "Скачивание книги WB Книги",
        input = "",
        input_hint = "books.wildberries.ru/ebook/{id}/… или {id}",
        description = "Вставьте адрес страницы книги (…/ebook/{id}/название) "
            .. "или id — короткий код из букв и цифр.",
        buttons = { {
            {
                text = "Отмена",
                callback = function() UIM:close(dialog) end,
            },
            {
                text = "Скачать",
                callback = function()
                    local value = (dialog:getInputText() or "")
                        :gsub("^%s*(.-)%s*$", "%1")
                    UIM:close(dialog)
                    local book_id = WBBooksContent.parse_book_id(value)
                    if not book_id then
                        show_info("Не удалось распознать id книги.\n"
                            .. "Пример: books.wildberries.ru/ebook/QZIlhwx4xp/…", 8)
                        return
                    end
                    show_info("Ищем путь публикации…")
                    local path, err = resolve_content_path(client, book_id)
                    if not path then
                        show_info("Путь публикации не найден:\n"
                            .. tostring(err), 12)
                        return
                    end
                    M.download_book_online(s, client, path)
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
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
        subtitle = authors_line(book),
        info = #info > 0 and table.concat(info, " · ") or nil,
    }
end

-- ------------------------------------------------------------------
-- Прогресс WB (site-API; доля 0..1, 1 = дочитана — HAR v2/v3 2026-12-20)
-- ------------------------------------------------------------------

-- Человекочитаемый статус: «Прочитана» / «Читаю N%» / «Не начата»;
-- nil — прогресса нет (сервис не ответил или позиции не знает).
local function progress_label(percent)
    percent = tonumber(percent)
    if not percent then return nil end
    if percent >= 1 then return "Прочитана" end
    if percent > 0 then
        return string.format("Читаю %d%%", math.floor(percent * 100 + 0.5))
    end
    return "Не начата"
end

-- Бейдж в строку списка: статус WB через « · » к существующим бейджам.
local function append_badge(badges, tag)
    if not tag then return badges end
    return badges and (badges .. " · " .. tag) or tag
end

-- GET прогресса одной книги → (label, percent, updated_at, cfi);
-- всё nil, если сервиса ответ без позиции (книга не в библиотеке).
local function fetch_progress(client, book_id)
    local resp = client:get_progress(book_id)
    if not resp.ok or type(resp.data) ~= "table" then return nil end
    local percent = tonumber(resp.data.progress_percent)
    if not percent then return nil end
    local pd = type(resp.data.progress_data) == "table"
        and resp.data.progress_data or {}
    return progress_label(percent), percent,
        tostring(resp.data.updated_at or ""), tostring(pd.cfi or "")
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

    -- скачивание: ридер-контур (HAR 2026-12-20) — публикация → EPUB
    items[#items + 1] = {
        text = "Скачать книгу (EPUB)…",
        callback = function()
            card_download(s, client, book, false)
        end,
    }
    items[#items + 1] = {
        text = "Скачать фрагмент (проба)…",
        callback = function()
            card_download(s, client, book, true)
        end,
    }

    -- прогресс WB: GET site-API (для книг «Мои книги» у сервиса есть
    -- позиция; для остальных — честное «позиции нет»)
    items[#items + 1] = {
        text = "Прогресс чтения (WB)…",
        callback = function()
            show_info("Загружаем прогресс…")
            local label, _percent, updated, cfi =
                fetch_progress(client, book.id)
            if not label then
                show_info("Прогресс WB не получен: у сервиса нет позиции "
                    .. "для этой книги (или она не в «Моих книгах» "
                    .. "аккаунта).", 12)
                return
            end
            show_info(string.format(
                "Прогресс WB: %s\nОбновлён: %s\nПозиция: %s",
                label,
                updated ~= "" and updated or "неизвестно",
                cfi ~= "" and cfi or "—"), 14)
        end,
    }

    -- «дочитана»: тот же PUT, что у сайта на финальной странице —
    -- percent=1, cfi последнего файла spine. Cfi — СТАРТ главы
    -- («файл.html!/2/4/2/2»): элементный хвост сайта
    -- («/2/4/2/2[elemId]:1») без рендера не вычислить; приём пути без
    -- [elemId] HAR-ом НЕ подтверждён (у сайта всегда с [elemId]) —
    -- при отказе сервиса пользователь увидит сообщение. Манифест —
    -- по пути публикации карточки.
    items[#items + 1] = {
        text = "Отметить прочитанной (прогресс 100%)…",
        callback = function()
            show_info("Ищем путь публикации…")
            local content_path = WBBooksContent.content_path_from_card(book)
            if not content_path then
                show_info("Нужна карточка с files.parsed/sample — пункт "
                    .. "работает для книг из «Моих книг».", 12)
                return
            end
            local r = client:postContent(content_path)
            if not r.ok then
                show_info("Манифест не получен:\n" .. tostring(r.error), 12)
                return
            end
            local manifest, merr =
                WBBooksContent.parse_manifest(r.body, client.json)
            if not manifest then
                show_info("Манифест не разобран:\n" .. tostring(merr), 12)
                return
            end
            local opf = ybopf.parse(manifest.opf_xml)
            if #opf.spine == 0 then
                show_info("Spine пустой — финальную главу не найти.", 12)
                return
            end
            local last_file = opf.spine[#opf.spine]:match("^(.-)#")
                or opf.spine[#opf.spine]
            local cfi = last_file .. "!/2/4/2/2"
            UIM:show(ConfirmBox:new{
                text = "Отправить в WB прогресс 100% («дочитана»)?\n"
                    .. "Позиция: " .. cfi,
                ok_text = "Отправить",
                cancel_text = "Отмена",
                ok_callback = function()
                    show_info("Отправляем прогресс…")
                    local save = client:save_progress(book.id, cfi, 1)
                    if save.ok then
                        show_info("Готово: в WB отмечено «Прочитана».", 10)
                    else
                        show_info("Не отправилось:\n" .. tostring(save.error), 12)
                    end
                end,
            })
        end,
    }

    items[#items + 1] = {
        text_block = "Чтение и покупка — на сайте books.wildberries.ru; "
            .. "файл собирается из публикации ридера и открывается "
            .. "системной читалкой.",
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

-- «Мои книги» — site-API (как окно /my-books сайта; HAR v3 2026-12-20):
-- GET /api/v2/catalog/book/my?book_type=book&category=0&limit=60&…
-- → {total_objects, total_books, total_audiobooks, counts_by_category,
-- books[]}. Нужны JWT-куки (wbid-sdk-access-token). Прогресс каждой
-- книги — отдельный GET /api/v1/acc/bookshelf/book/{id}/progress
-- (библиотека личная, страниц немного); в строку — статус «Читаю N%» /
-- «Прочитана». Карточки books[] несут files.parsed — «Скачать книгу»
-- в карточке качает полную публикацию без вывода пути из sample.
function M.my_books_flow(s, client)
    show_info("Загружаем «Мои книги»…")
    local resp = client:my_books{ category = 0, limit = 60, offset = 0 }
    if not resp.ok then
        show_info("«Мои книги» не получены:\n" .. tostring(resp.error), 12)
        return
    end
    local d = resp.data or {}
    local books = type(d.books) == "table" and d.books or {}
    if #books == 0 then
        show_info(string.format(
            "Список пуст (счётчики: книг %s, аудио %s).",
            tostring(d.total_books or "?"),
            tostring(d.total_audiobooks or "?")), 12)
        return
    end
    local items = {}
    for _, book in ipairs(books) do
        if type(book) == "table" and (book.name or book.id) then
            local row = book_row(book)
            local badges = row.info
            -- статус чтения: по одному GET на книгу (ошибка одной —
            -- не фатальна, бейджа просто не будет)
            if book.id then
                local label = fetch_progress(client, book.id)
                if label then badges = append_badge(badges, label) end
            end
            items[#items + 1] = {
                text = row.text,
                card = { author = row.subtitle, badges = badges },
                callback = function() book_card(s, client, book) end,
            }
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
        text = "Скачать книгу по ссылке/id…",
        callback = function()
            online_flow(s, function(client)
                M.download_by_id_flow(s, client)
            end)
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

    show_items("WB Книги", items, { back = false })
end

return M
